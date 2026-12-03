// Versioned, Foundation-only, non-PII session snapshot representation for `WMState`.
//
// Captures the complete tiling state (active synced workspace, focused display, per-display
// workspace trees with split axes, child order, and weights, zoom `viewRoot`, per-workspace
// `focus`, `evacuatedDisplays`, `fullScreenSlots`, and `minimumSizes`) alongside minimal window
// matching metadata (`windowID`, `processID`, `bundleIdentifier`, per-app `ordinal`, and optional
// pre-tiling `originalFrame` for unclean crash recovery). Window titles, document names, and user
// paths are deliberately excluded so persisted layout state carries no personal data.

import Foundation

/// Validation helpers shared between `WMCore` snapshot decoding and `WMPlatform` POSIX storage.
public enum SessionValidation {
    public enum Limit {
        /// Maximum UTF-8 byte length of XNU `kern.bootsessionuuid`.
        public static let maxBootSessionIDBytes = 64
        /// Maximum UTF-8 byte length of a macOS bundle identifier.
        public static let maxBundleIDBytes = 255
    }

    /// Validates an XNU boot session UUID (`kern.bootsessionuuid`): non-empty ASCII alphanumerics
    /// and hyphens only, bounded to `Limit.maxBootSessionIDBytes`.
    public static func isValidBootSessionID(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= Limit.maxBootSessionIDBytes
            && value.utf8.allSatisfy { byte in
                (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                    || (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte)
                    || (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
                    || byte == UInt8(ascii: "-")
            }
    }

    /// Validates an observed macOS bundle identifier: non-empty ASCII `[A-Za-z0-9._-]` within
    /// `Limit.maxBundleIDBytes`, rejecting whitespace, slashes, and control characters so untrusted
    /// files or apps can never inject arbitrary text into persisted match keys.
    public static func isValidBundleIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= Limit.maxBundleIDBytes
            && value.unicodeScalars.allSatisfy { scalar in
                ASCIIScalar.isIdentifier(scalar) || scalar == "."
            }
    }
}

/// Non-PII window matching metadata supplied by the platform layer when capturing a snapshot.
public struct SessionWindowMetadata: Equatable, Sendable {
    public let windowID: WindowID
    public let processID: Int32
    public let bundleIdentifier: String?
    /// 0-based per-app window ordinal used only for restarted-app and cross-reboot fallback.
    public let ordinal: Int
    /// Pre-tiling frame preserved during live tiling so unclean `SIGKILL` recovery with tiling ON
    /// restores true pre-tiling frames when tiling is later disabled; nil after clean restore.
    public let originalFrame: Rect?

    public init(
        windowID: WindowID,
        processID: Int32,
        bundleIdentifier: String? = nil,
        ordinal: Int = 0,
        originalFrame: Rect? = nil
    ) {
        self.windowID = windowID
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.ordinal = ordinal
        self.originalFrame = originalFrame
    }
}

/// Live window discovered at startup when reconciling a persisted `WMSessionSnapshot`.
public struct SessionLiveWindow: Equatable, Sendable {
    public let id: WindowID
    public let processID: Int32
    public let bundleIdentifier: String?
    /// 0-based deterministic ordinal among live windows of the same `bundleIdentifier`.
    public let ordinal: Int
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
        ordinal: Int = 0,
        display: DisplayID? = nil,
        ruleWorkspace: Coord? = nil,
        isFullScreen: Bool = false
    ) {
        self.id = id
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.ordinal = ordinal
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
    public static let currentVersion = 1

    /// Hard structural bounds enforced during both decoding and capture so hostile or corrupted
    /// files fail closed without unbounded memory or stack growth.
    public enum Limit {
        public static let maxBytes = 256 * 1024
        public static let maxWorkspaces = 256
        public static let maxDisplaysPerWorkspace = 32
        public static let maxWindows = 512
        public static let maxNodes = 4096
        public static let maxTreeDepth = 128
    }

    public struct CoordRecord: Codable, Equatable, Hashable, Comparable, Sendable {
        public let x: Int
        public let y: Int

        public init(_ coord: Coord) {
            x = coord.x
            y = coord.y
        }

        public init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }

        public var coord: Coord {
            Coord(x: x, y: y)
        }

        public static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.y, lhs.x) < (rhs.y, rhs.x)
        }
    }

    public struct RectRecord: Codable, Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double

        public init(_ rect: Rect) {
            x = rect.x
            y = rect.y
            width = rect.width
            height = rect.height
        }

        public var rect: Rect {
            Rect(x: x, y: y, width: width, height: height)
        }
    }

    public struct SizeRecord: Codable, Equatable, Sendable {
        public let width: Double
        public let height: Double

        public init(_ size: Size) {
            width = size.width
            height = size.height
        }

        public var size: Size {
            Size(width: width, height: height)
        }
    }

    public enum AxisRecord: String, Codable, Equatable, Sendable {
        case horizontal
        case vertical

        public init(_ axis: Axis) {
            switch axis {
            case .horizontal: self = .horizontal
            case .vertical: self = .vertical
            }
        }

        public var axis: Axis {
            switch self {
            case .horizontal: .horizontal
            case .vertical: .vertical
            }
        }
    }

    public struct SplitChildRecord: Codable, Equatable, Sendable {
        public let weight: Double
        public let node: NodeRecord

        public init(weight: Double, node: NodeRecord) {
            self.weight = weight
            self.node = node
        }
    }

    /// Tagged node representation so leaf windows and split containers cannot share ambiguous fields.
    public struct NodeRecord: Codable, Equatable, Sendable {
        public let id: UInt64
        public let windowID: UInt32?
        public let axis: AxisRecord?
        public let children: [SplitChildRecord]?

        public init(id: UInt64, windowID: UInt32) {
            self.id = id
            self.windowID = windowID
            axis = nil
            children = nil
        }

        public init(id: UInt64, axis: AxisRecord, children: [SplitChildRecord]) {
            self.id = id
            windowID = nil
            self.axis = axis
            self.children = children
        }

        init(from node: Node) {
            id = node.id.rawValue
            switch node.content {
            case let .window(window):
                windowID = window.rawValue
                axis = nil
                children = nil
            case let .split(split):
                windowID = nil
                axis = AxisRecord(split.axis)
                children = split.children.map { SplitChildRecord(weight: $0.weight, node: NodeRecord(from: $0.node)) }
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
        public let coord: CoordRecord
        public let displays: [DisplayWorkspaceRecord]

        public init(coord: CoordRecord, displays: [DisplayWorkspaceRecord]) {
            self.coord = coord
            self.displays = displays
        }
    }

    /// Non-PII match metadata and optional pre-tiling frame for one managed window.
    public struct WindowRecord: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let processID: Int32
        public let bundleIdentifier: String?
        public let ordinal: Int
        public let originalFrame: RectRecord?

        public init(
            windowID: UInt32,
            processID: Int32,
            bundleIdentifier: String?,
            ordinal: Int,
            originalFrame: RectRecord?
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

    public enum FullScreenLocationKind: String, Codable, Equatable, Sendable {
        case soleRoot
        case split
    }

    public struct FullScreenLocationRecord: Codable, Equatable, Sendable {
        public let kind: FullScreenLocationKind
        public let parentNode: UInt64?
        public let axis: AxisRecord?
        public let anchorNode: UInt64?
        public let anchorWindow: UInt32?
        public let insertAfterAnchor: Bool?
        public let weight: Double?

        public static let soleRoot = Self(
            kind: .soleRoot,
            parentNode: nil,
            axis: nil,
            anchorNode: nil,
            anchorWindow: nil,
            insertAfterAnchor: nil,
            weight: nil
        )

        init(from location: FullScreenSlot.Location) {
            switch location {
            case .soleRoot:
                self = .soleRoot
            case let .split(parentNode, axis, anchorNode, anchorWindow, insertAfterAnchor, weight):
                kind = .split
                self.parentNode = parentNode.rawValue
                self.axis = AxisRecord(axis)
                self.anchorNode = anchorNode?.rawValue
                self.anchorWindow = anchorWindow?.rawValue
                self.insertAfterAnchor = insertAfterAnchor
                self.weight = weight.isFinite
                    ? min(max(weight, Split.minimumShare), Split.maximumRestoredWeight)
                    : Split.unitWeight
            }
        }

        public init(
            kind: FullScreenLocationKind,
            parentNode: UInt64?,
            axis: AxisRecord?,
            anchorNode: UInt64?,
            anchorWindow: UInt32?,
            insertAfterAnchor: Bool?,
            weight: Double?
        ) {
            self.kind = kind
            self.parentNode = parentNode
            self.axis = axis
            self.anchorNode = anchorNode
            self.anchorWindow = anchorWindow
            self.insertAfterAnchor = insertAfterAnchor
            self.weight = weight
        }
    }

    public struct FullScreenSlotRecord: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let workspace: CoordRecord
        public let displayID: UInt32
        public let location: FullScreenLocationRecord

        public init(
            windowID: UInt32,
            workspace: CoordRecord,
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
        public let size: SizeRecord

        public init(windowID: UInt32, size: SizeRecord) {
            self.windowID = windowID
            self.size = size
        }
    }

    public let version: Int
    public let bootSessionID: String?
    /// True when written after a graceful stop restored every responsive window to its original
    /// desktop frame; false while tiling is actively running (so `SIGKILL` recovery adopts saved
    /// `originalFrame`s even for previously-visible tiled windows).
    public let cleanShutdown: Bool
    public let currentCoord: CoordRecord
    public let focusedDisplay: UInt32
    public let workspaces: [WorkspaceCellRecord]
    public let windows: [WindowRecord]
    public let evacuatedDisplays: [EvacuatedDisplayRecord]
    public let fullScreenSlots: [FullScreenSlotRecord]
    public let minimumSizes: [MinimumSizeRecord]

    public init(
        version: Int = currentVersion,
        bootSessionID: String?,
        cleanShutdown: Bool,
        currentCoord: CoordRecord,
        focusedDisplay: UInt32,
        workspaces: [WorkspaceCellRecord],
        windows: [WindowRecord],
        evacuatedDisplays: [EvacuatedDisplayRecord],
        fullScreenSlots: [FullScreenSlotRecord],
        minimumSizes: [MinimumSizeRecord]
    ) {
        self.version = version
        self.bootSessionID = bootSessionID
        self.cleanShutdown = cleanShutdown
        self.currentCoord = currentCoord
        self.focusedDisplay = focusedDisplay
        self.workspaces = workspaces
        self.windows = windows
        self.evacuatedDisplays = evacuatedDisplays
        self.fullScreenSlots = fullScreenSlots
        self.minimumSizes = minimumSizes
    }

    /// Captures a deterministic snapshot of `state` and its managed windows' non-PII metadata.
    ///
    /// Windows referenced in `state` (trees or native full-screen slots) without an entry in
    /// `windows` receive deterministic fallback metadata (`processID = 1`, `bundleIdentifier = nil`),
    /// while any metadata entry for an unmanaged window is dropped so the snapshot stays strictly
    /// consistent with `state`.
    public static func capture(
        from state: WMState,
        windows metadata: [SessionWindowMetadata],
        bootSessionID: String?,
        cleanShutdown: Bool
    ) -> WMSessionSnapshot {
        let validBootID = bootSessionID.flatMap { SessionValidation.isValidBootSessionID($0) ? $0 : nil }
        let workspaceRecords: [WorkspaceCellRecord] = state.grid.cells.keys.sorted().compactMap { coord in
            guard let cell = state.grid.cells[coord] else { return nil }
            let displays: [DisplayWorkspaceRecord] = cell.displays.keys.sorted().compactMap { displayID in
                guard let tree = cell.displays[displayID],
                      let root = tree.root,
                      let viewRoot = tree.viewRoot,
                      let focus = tree.focus
                else { return nil }
                return DisplayWorkspaceRecord(
                    displayID: displayID.rawValue,
                    root: NodeRecord(from: root),
                    viewRoot: viewRoot.rawValue,
                    focus: focus.rawValue
                )
            }
            guard !displays.isEmpty else { return nil }
            return WorkspaceCellRecord(coord: CoordRecord(coord), displays: displays)
        }

        let orderedWindowIDs = orderedManagedWindowIDs(in: state)
        let metadataByID = Dictionary(
            metadata.filter { $0.windowID.rawValue > 0 && $0.processID > 0 }.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let windowRecords = buildWindowRecords(orderedWindowIDs: orderedWindowIDs, metadataByID: metadataByID)

        let evacuatedRecords = state.evacuatedDisplays.keys.sorted().compactMap { windowID -> EvacuatedDisplayRecord? in
            guard let displayID = state.evacuatedDisplays[windowID], displayID.rawValue > 0 else { return nil }
            return EvacuatedDisplayRecord(windowID: windowID.rawValue, displayID: displayID.rawValue)
        }
        let fullScreenRecords = state.fullScreenSlots.keys.sorted().compactMap { windowID -> FullScreenSlotRecord? in
            guard let slot = state.fullScreenSlots[windowID] else { return nil }
            return FullScreenSlotRecord(
                windowID: windowID.rawValue,
                workspace: CoordRecord(slot.workspace),
                displayID: slot.display.rawValue,
                location: FullScreenLocationRecord(from: slot.location)
            )
        }
        let minimumSizeRecords = state.minimumSizes.keys.sorted().compactMap { windowID -> MinimumSizeRecord? in
            guard let size = state.minimumSizes[windowID] else { return nil }
            return MinimumSizeRecord(windowID: windowID.rawValue, size: SizeRecord(size.raised(to: .smallestWindow)))
        }

        return WMSessionSnapshot(
            version: currentVersion,
            bootSessionID: validBootID,
            cleanShutdown: cleanShutdown,
            currentCoord: CoordRecord(state.currentCoord),
            focusedDisplay: state.focusedDisplay.rawValue,
            workspaces: workspaceRecords,
            windows: windowRecords,
            evacuatedDisplays: evacuatedRecords,
            fullScreenSlots: fullScreenRecords,
            minimumSizes: minimumSizeRecords
        )
    }

    /// Encodes a validated snapshot into deterministic JSON within `Limit.maxBytes`, or nil.
    public func encode() -> Data? {
        guard isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), data.count <= Limit.maxBytes else { return nil }
        return data
    }

    /// Decodes and strictly validates a JSON snapshot within `Limit.maxBytes`, failing closed.
    public static func decode(from data: Data) -> WMSessionSnapshot? {
        guard data.count <= Limit.maxBytes,
              let snapshot = try? JSONDecoder().decode(WMSessionSnapshot.self, from: data),
              snapshot.isValid
        else { return nil }
        return snapshot
    }

    /// True when the snapshot satisfies every schema, structural, bounds, uniqueness, and
    /// referential invariant required for safe replay.
    public var isValid: Bool {
        guard version == Self.currentVersion,
              focusedDisplay > 0,
              bootSessionID.map(SessionValidation.isValidBootSessionID) ?? true,
              workspaces.count <= Limit.maxWorkspaces,
              windows.count <= Limit.maxWindows,
              evacuatedDisplays.count <= Limit.maxWindows,
              fullScreenSlots.count <= Limit.maxWindows,
              minimumSizes.count <= Limit.maxWindows
        else { return false }

        var seenCoords: Set<CoordRecord> = []
        var accumulator = ValidationAccumulator()

        for cell in workspaces {
            guard seenCoords.insert(cell.coord).inserted,
                  !cell.displays.isEmpty,
                  cell.displays.count <= Limit.maxDisplaysPerWorkspace
            else { return false }
            var seenDisplays: Set<UInt32> = []
            for displayWorkspace in cell.displays {
                guard displayWorkspace.displayID > 0,
                      seenDisplays.insert(displayWorkspace.displayID).inserted,
                      validateDisplayWorkspace(displayWorkspace, accumulator: &accumulator)
                else { return false }
            }
        }
        let treeWindows = accumulator.treeWindows

        var fullScreenWindows: Set<UInt32> = []
        for slot in fullScreenSlots {
            guard slot.windowID > 0,
                  slot.displayID > 0,
                  !treeWindows.contains(slot.windowID),
                  fullScreenWindows.insert(slot.windowID).inserted,
                  validateFullScreenLocation(slot.location)
            else { return false }
        }

        let managedWindows = treeWindows.union(fullScreenWindows)
        guard managedWindows.count <= Limit.maxWindows else { return false }

        var seenMetadataWindows: Set<UInt32> = []
        var seenBundleOrdinals: [String: Set<Int>] = [:]
        for record in windows {
            guard record.windowID > 0,
                  record.processID > 0,
                  record.ordinal >= 0,
                  record.ordinal < Limit.maxWindows,
                  managedWindows.contains(record.windowID),
                  seenMetadataWindows.insert(record.windowID).inserted
            else { return false }
            if let bundleID = record.bundleIdentifier {
                guard SessionValidation.isValidBundleIdentifier(bundleID) else { return false }
                let key = bundleID.asciiLowercased
                guard seenBundleOrdinals[key, default: []].insert(record.ordinal).inserted else { return false }
            }
            if let frame = record.originalFrame, !frame.rect.isUsable {
                return false
            }
        }
        guard seenMetadataWindows == managedWindows else { return false }

        var seenEvacuated: Set<UInt32> = []
        for entry in evacuatedDisplays {
            guard entry.windowID > 0,
                  entry.displayID > 0,
                  treeWindows.contains(entry.windowID),
                  seenEvacuated.insert(entry.windowID).inserted
            else { return false }
        }

        var seenMinimums: Set<UInt32> = []
        for entry in minimumSizes {
            guard entry.windowID > 0,
                  managedWindows.contains(entry.windowID),
                  seenMinimums.insert(entry.windowID).inserted,
                  entry.size.size.raised(to: .smallestWindow) == entry.size.size
            else { return false }
        }

        return true
    }

    private struct ValidationAccumulator {
        var seenNodes: Set<UInt64> = []
        var treeWindows: Set<UInt32> = []
        var totalNodes = 0
    }

    private struct WorkspaceValidation {
        var path: [Int] = []
        var nodes: [UInt64: (isWindow: Bool, path: [Int])] = [:]
    }

    private func validateDisplayWorkspace(
        _ displayWorkspace: DisplayWorkspaceRecord,
        accumulator: inout ValidationAccumulator
    ) -> Bool {
        var workspace = WorkspaceValidation()
        guard validateNode(
                  displayWorkspace.root,
                  depth: 0,
                  accumulator: &accumulator,
                  workspace: &workspace
              ),
              let viewInfo = workspace.nodes[displayWorkspace.viewRoot],
              let focusInfo = workspace.nodes[displayWorkspace.focus],
              focusInfo.isWindow,
              focusInfo.path.starts(with: viewInfo.path)
        else { return false }
        return true
    }

    private func validateNode(
        _ node: NodeRecord,
        depth: Int,
        accumulator: inout ValidationAccumulator,
        workspace: inout WorkspaceValidation
    ) -> Bool {
        guard depth <= Limit.maxTreeDepth,
              accumulator.totalNodes < Limit.maxNodes,
              accumulator.seenNodes.insert(node.id).inserted
        else { return false }
        accumulator.totalNodes += 1

        if let windowID = node.windowID {
            guard node.axis == nil,
                  node.children == nil,
                  windowID > 0,
                  accumulator.treeWindows.count < Limit.maxWindows,
                  accumulator.treeWindows.insert(windowID).inserted
            else { return false }
            workspace.nodes[node.id] = (isWindow: true, path: workspace.path)
            return true
        }

        guard let children = node.children,
              node.axis != nil,
              !children.isEmpty,
              children.count <= Limit.maxWindows
        else { return false }

        let floor = Split.minimumShare * (1 - WMState.weightTolerance)
        var totalWeight = 0.0
        for child in children {
            guard child.weight.isFinite, child.weight >= floor, child.weight <= Double(Limit.maxWindows) else {
                return false
            }
            totalWeight += child.weight
        }
        let expected = Double(children.count)
        guard totalWeight.isFinite, abs(totalWeight - expected) <= expected * WMState.weightTolerance else {
            return false
        }

        workspace.nodes[node.id] = (isWindow: false, path: workspace.path)
        for (index, child) in children.enumerated() {
            workspace.path.append(index)
            let valid = validateNode(
                child.node,
                depth: depth + 1,
                accumulator: &accumulator,
                workspace: &workspace
            )
            workspace.path.removeLast()
            guard valid else { return false }
        }
        return true
    }

    private func validateFullScreenLocation(_ location: FullScreenLocationRecord) -> Bool {
        switch location.kind {
        case .soleRoot:
            return location.parentNode == nil
                && location.axis == nil
                && location.anchorNode == nil
                && location.anchorWindow == nil
                && location.insertAfterAnchor == nil
                && location.weight == nil
        case .split:
            guard location.parentNode != nil,
                  location.axis != nil,
                  location.insertAfterAnchor != nil,
                  let weight = location.weight,
                  weight.isFinite,
                  weight >= Split.minimumShare * (1 - WMState.weightTolerance),
                  weight <= Double(Limit.maxWindows)
            else { return false }
            if let anchorWindow = location.anchorWindow, anchorWindow == 0 {
                return false
            }
            return true
        }
    }

    /// Deterministic ordering of every window held in `state` (workspace trees first in
    /// `(coord, display, layout)` order, then native full-screen slots in window ID order) so
    /// per-app ordinals remain stable across saves.
    private static func orderedManagedWindowIDs(in state: WMState) -> [WindowID] {
        var ordered: [WindowID] = []
        var seen: Set<WindowID> = []
        for coord in state.grid.cells.keys.sorted() {
            guard let cell = state.grid.cells[coord] else { continue }
            for displayID in cell.displays.keys.sorted() {
                for windowID in cell.tree(for: displayID).windows where seen.insert(windowID).inserted {
                    ordered.append(windowID)
                }
            }
        }
        for windowID in state.fullScreenWindows where seen.insert(windowID).inserted {
            ordered.append(windowID)
        }
        return ordered
    }

    /// Normalizes per-app ordinals to dense unique `0..<count` values per lowercased bundle ID,
    /// sorting windows of each app by caller-provided ordinal then layout order.
    private static func buildWindowRecords(
        orderedWindowIDs: [WindowID],
        metadataByID: [WindowID: SessionWindowMetadata]
    ) -> [WindowRecord] {
        let rankByID = Dictionary(uniqueKeysWithValues: orderedWindowIDs.enumerated().map { ($0.element, $0.offset) })
        var byBundle: [String: [WindowID]] = [:]
        var unbundled: [WindowID] = []

        for windowID in orderedWindowIDs {
            let bundle = metadataByID[windowID]?.bundleIdentifier
                .flatMap { SessionValidation.isValidBundleIdentifier($0) ? $0 : nil }
            if let bundle {
                byBundle[bundle.asciiLowercased, default: []].append(windowID)
            } else {
                unbundled.append(windowID)
            }
        }

        var ordinalByWindow: [WindowID: Int] = [:]
        for (_, ids) in byBundle {
            let sorted = ids.sorted { lhs, rhs in
                let leftOrd = metadataByID[lhs]?.ordinal ?? Int.max
                let rightOrd = metadataByID[rhs]?.ordinal ?? Int.max
                if leftOrd != rightOrd {
                    return leftOrd < rightOrd
                }
                return (rankByID[lhs] ?? 0) < (rankByID[rhs] ?? 0)
            }
            for (index, id) in sorted.enumerated() {
                ordinalByWindow[id] = index
            }
        }
        for id in unbundled {
            ordinalByWindow[id] = 0
        }

        return orderedWindowIDs.sorted().map { windowID in
            let meta = metadataByID[windowID]
            let validBundle = meta?.bundleIdentifier
                .flatMap { SessionValidation.isValidBundleIdentifier($0) ? $0 : nil }
            let validOriginal = meta?.originalFrame.flatMap { $0.isUsable ? RectRecord($0) : nil }
            return WindowRecord(
                windowID: windowID.rawValue,
                processID: meta?.processID ?? 1,
                bundleIdentifier: validBundle,
                ordinal: ordinalByWindow[windowID] ?? 0,
                originalFrame: validOriginal
            )
        }
    }
}
