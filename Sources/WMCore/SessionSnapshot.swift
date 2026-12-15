// Versioned, Foundation-only, non-PII session snapshot representation for `WMState`.
//
// Captures the complete tiling state (active synced workspace, primary and focused display,
// per-display workspace trees with split axes, child order, and weights, zoom `viewRoot`,
// per-workspace `focus`, `evacuatedDisplays`, `promotedSecondaryWindows`, `fullScreenSlots`, and
// `minimumSizes`) alongside minimal window matching metadata (`windowID`, `processID`,
// `bundleIdentifier`, per-app `ordinal`, and optional pre-tiling `originalFrame` for unclean crash
// recovery). Window titles, document names, and user paths are deliberately excluded so persisted
// layout state carries no personal data.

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
            && value.unicodeScalars.allSatisfy { scalar in
                ASCIIScalar.isAlphanumeric(scalar) || scalar == ASCIIScalar.hyphen
            }
    }

    /// Validates an observed macOS bundle identifier: non-empty ASCII `[A-Za-z0-9._-]` within
    /// `Limit.maxBundleIDBytes`, rejecting whitespace, slashes, and control characters so untrusted
    /// files or apps can never inject arbitrary text into persisted match keys.
    public static func isValidBundleIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= Limit.maxBundleIDBytes
            && value.unicodeScalars.allSatisfy { scalar in
                ASCIIScalar.isIdentifier(scalar) || scalar == ASCIIScalar.period
            }
    }
}

/// Non-PII window matching metadata supplied by the platform layer when capturing a snapshot.
public struct SessionWindowMetadata: Equatable, Sendable {
    public let windowID: WindowID
    public let processID: Int32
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

    /// Captures a deterministic snapshot of `state` and its managed windows' non-PII metadata.
    ///
    /// Dense `0..<count` per-bundle ordinals are assigned in `state.orderedWindows` order using
    /// locale-independent ASCII folding. Windows referenced in `state` without an entry in
    /// `windows` receive deterministic fallback metadata (`processID = 1`, `bundleIdentifier = nil`),
    /// while any metadata entry for an unmanaged window is dropped.
    public static func capture(
        from state: WMState,
        windows metadata: [SessionWindowMetadata],
        bootSessionID: String?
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
            return WorkspaceCellRecord(coord: coord, displays: displays)
        }

        let metadataByID = Dictionary(
            metadata.filter { $0.windowID.rawValue > 0 && $0.processID > 0 }.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let windowRecords = buildWindowRecords(
            orderedWindowIDs: state.orderedWindows,
            metadataByID: metadataByID
        )

        let evacuatedRecords = state.evacuatedDisplays.keys.sorted().compactMap { windowID -> EvacuatedDisplayRecord? in
            guard let displayID = state.evacuatedDisplays[windowID], displayID.rawValue > 0 else { return nil }
            return EvacuatedDisplayRecord(windowID: windowID.rawValue, displayID: displayID.rawValue)
        }
        let fullScreenRecords = state.fullScreenSlots.keys.sorted().compactMap { windowID -> FullScreenSlotRecord? in
            guard let slot = state.fullScreenSlots[windowID] else { return nil }
            return FullScreenSlotRecord(
                windowID: windowID.rawValue,
                workspace: slot.workspace,
                displayID: slot.display.rawValue,
                location: FullScreenLocationRecord(from: slot.location)
            )
        }
        let minimumSizeRecords = state.minimumSizes.keys.sorted().compactMap { windowID -> MinimumSizeRecord? in
            guard let size = state.minimumSizes[windowID] else { return nil }
            return MinimumSizeRecord(windowID: windowID.rawValue, size: size.raised(to: .smallestWindow))
        }

        return WMSessionSnapshot(
            version: currentVersion,
            bootSessionID: validBootID,
            currentCoord: state.currentCoord,
            primaryDisplay: state.primaryDisplay.rawValue,
            focusedDisplay: state.focusedDisplay.rawValue,
            workspaces: workspaceRecords,
            windows: windowRecords,
            evacuatedDisplays: evacuatedRecords,
            promotedSecondaryWindows: state.promotedSecondary.map(\.rawValue).sorted(),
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
              primaryDisplay.map({ $0 > 0 }) ?? true,
              focusedDisplay > 0,
              bootSessionID.map(SessionValidation.isValidBootSessionID) ?? true,
              workspaces.count <= Limit.maxWorkspaces,
              windows.count <= Limit.maxWindows,
              evacuatedDisplays.count <= Limit.maxWindows,
              promotedSecondaryWindows.count <= Limit.maxWindows,
              fullScreenSlots.count <= Limit.maxWindows,
              minimumSizes.count <= Limit.maxWindows
        else { return false }

        var seenCoords: Set<Coord> = []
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
                      validateDisplayWorkspace(
                          displayWorkspace,
                          isPrimary: displayWorkspace.displayID == primaryDisplay,
                          accumulator: &accumulator
                      )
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
            if slot.displayID == primaryDisplay {
                accumulator.primaryWindows.insert(slot.windowID)
            }
        }

        let managedWindows = treeWindows.union(fullScreenWindows)
        guard managedWindows.count <= Limit.maxWindows,
              validateWindows(managedWindows: managedWindows),
              let evacuatedWindows = validateEvacuatedDisplays(treeWindows: treeWindows),
              validatePromotedSecondary(
                  managedWindows: managedWindows,
                  evacuatedWindows: evacuatedWindows,
                  primaryWindows: accumulator.primaryWindows
              ),
              validateMinimumSizes(managedWindows: managedWindows)
        else { return false }
        return true
    }

    private struct ValidationAccumulator {
        var seenNodes: Set<UInt64> = []
        var treeWindows: Set<UInt32> = []
        var primaryWindows: Set<UInt32> = []
        var totalNodes = 0
    }

    private struct WorkspaceValidation {
        var path: [Int] = []
        var nodes: [UInt64: (isWindow: Bool, path: [Int])] = [:]
    }

    private func validateWindows(managedWindows: Set<UInt32>) -> Bool {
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
            if let frame = record.originalFrame, !frame.isUsable {
                return false
            }
        }
        return seenMetadataWindows == managedWindows
    }

    private func validateEvacuatedDisplays(treeWindows: Set<UInt32>) -> Set<UInt32>? {
        var seenEvacuated: Set<UInt32> = []
        for entry in evacuatedDisplays {
            guard entry.windowID > 0,
                  entry.displayID > 0,
                  treeWindows.contains(entry.windowID),
                  seenEvacuated.insert(entry.windowID).inserted
            else { return nil }
        }
        return seenEvacuated
    }

    /// Rejects non-empty secondary-affinity records unless `primaryDisplay` is declared and every
    /// listed window is unique, owned by `primaryDisplay`, and disjoint from `evacuatedDisplays`.
    private func validatePromotedSecondary(
        managedWindows: Set<UInt32>,
        evacuatedWindows: Set<UInt32>,
        primaryWindows: Set<UInt32>
    ) -> Bool {
        guard !promotedSecondaryWindows.isEmpty else { return true }
        guard primaryDisplay != nil else { return false }
        var seen: Set<UInt32> = []
        for windowID in promotedSecondaryWindows {
            guard windowID > 0,
                  managedWindows.contains(windowID),
                  primaryWindows.contains(windowID),
                  !evacuatedWindows.contains(windowID),
                  seen.insert(windowID).inserted
            else { return false }
        }
        return true
    }

    private func validateMinimumSizes(managedWindows: Set<UInt32>) -> Bool {
        var seenMinimums: Set<UInt32> = []
        for entry in minimumSizes {
            guard entry.windowID > 0,
                  managedWindows.contains(entry.windowID),
                  seenMinimums.insert(entry.windowID).inserted,
                  entry.size.raised(to: .smallestWindow) == entry.size
            else { return false }
        }
        return true
    }

    private func validateDisplayWorkspace(
        _ displayWorkspace: DisplayWorkspaceRecord,
        isPrimary: Bool,
        accumulator: inout ValidationAccumulator
    ) -> Bool {
        var workspace = WorkspaceValidation()
        guard validateNode(
                  displayWorkspace.root,
                  depth: 0,
                  isPrimary: isPrimary,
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
        isPrimary: Bool,
        accumulator: inout ValidationAccumulator,
        workspace: inout WorkspaceValidation
    ) -> Bool {
        guard depth <= Limit.maxTreeDepth,
              accumulator.totalNodes < Limit.maxNodes,
              accumulator.seenNodes.insert(node.id).inserted
        else { return false }
        accumulator.totalNodes += 1

        switch node.content {
        case let .window(windowID):
            guard windowID > 0,
                  accumulator.treeWindows.count < Limit.maxWindows,
                  accumulator.treeWindows.insert(windowID).inserted
            else { return false }
            if isPrimary {
                accumulator.primaryWindows.insert(windowID)
            }
            workspace.nodes[node.id] = (isWindow: true, path: workspace.path)
            return true

        case let .split(_, children):
            guard !children.isEmpty, children.count <= Limit.maxWindows else { return false }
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
                    isPrimary: isPrimary,
                    accumulator: &accumulator,
                    workspace: &workspace
                )
                workspace.path.removeLast()
                guard valid else { return false }
            }
            return true
        }
    }

    private func validateFullScreenLocation(_ location: FullScreenLocationRecord) -> Bool {
        switch location {
        case .soleRoot:
            return true
        case let .split(_, _, _, anchorWindow, _, weight):
            guard weight.isFinite,
                  weight >= Split.minimumShare * (1 - WMState.weightTolerance),
                  weight <= Double(Limit.maxWindows)
            else { return false }
            return anchorWindow.map { $0 > 0 } ?? true
        }
    }

    /// Assigns dense unique `0..<count` ordinals per ASCII-lowercased bundle ID in a single pass
    /// over `orderedWindowIDs`, returning records sorted by window ID for deterministic JSON output.
    private static func buildWindowRecords(
        orderedWindowIDs: [WindowID],
        metadataByID: [WindowID: SessionWindowMetadata]
    ) -> [WindowRecord] {
        var nextOrdinalByBundle: [String: Int] = [:]
        var records: [WindowRecord] = []
        records.reserveCapacity(orderedWindowIDs.count)

        for windowID in orderedWindowIDs {
            let meta = metadataByID[windowID]
            let validBundle = meta?.bundleIdentifier
                .flatMap { SessionValidation.isValidBundleIdentifier($0) ? $0 : nil }
            let ordinal: Int
            if let validBundle {
                let key = validBundle.asciiLowercased
                ordinal = nextOrdinalByBundle[key, default: 0]
                nextOrdinalByBundle[key] = ordinal + 1
            } else {
                ordinal = 0
            }
            let validOriginal = meta?.originalFrame.flatMap { $0.isUsable ? $0 : nil }
            records.append(WindowRecord(
                windowID: windowID.rawValue,
                processID: meta?.processID ?? Limit.fallbackProcessID,
                bundleIdentifier: validBundle,
                ordinal: ordinal,
                originalFrame: validOriginal
            ))
        }
        return records.sorted { $0.windowID < $1.windowID }
    }
}
