// Bounded snapshot capture, deterministic JSON codec, and fail-closed structural validation for
// `WMSessionSnapshot`.
//
// Separated from `SessionSnapshot.swift` so the versioned Codable wire schema stays concise while
// every structural invariant, resource cap, and referential check lives in one auditable module.

import Foundation

public extension WMSessionSnapshot {
    /// Captures a deterministic snapshot of `state` and its managed windows' non-PII metadata.
    ///
    /// Dense `0..<count` per-bundle ordinals are assigned in `state.orderedWindows` order using
    /// locale-independent ASCII folding. Windows referenced in `state` without an entry in
    /// `windows` receive deterministic fallback metadata (`processID = 1`, `bundleIdentifier = nil`),
    /// while any metadata entry for an unmanaged window is dropped.
    static func capture(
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

        // Drop invalid caller metadata so capture falls back to safe defaults instead of emitting
        // an undecodable snapshot.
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
    ///
    /// Runs `isValid` before encoding so corrupted in-memory snapshots are never written, and sorts
    /// keys so encoded bytes are reproducible across runs.
    func encode() -> Data? {
        guard isValid else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), data.count <= Limit.maxBytes else { return nil }
        return data
    }

    /// Decodes and strictly validates a JSON snapshot within `Limit.maxBytes`, failing closed.
    static func decode(from data: Data) -> WMSessionSnapshot? {
        guard data.count <= Limit.maxBytes,
              let snapshot = try? JSONDecoder().decode(WMSessionSnapshot.self, from: data),
              snapshot.isValid
        else { return nil }
        return snapshot
    }

    /// True when the snapshot satisfies every schema, structural, bounds, uniqueness, and
    /// referential invariant required for safe replay.
    var isValid: Bool {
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

    /// Enforces a 1:1 bijection between metadata records and managed windows while rejecting
    /// duplicate `(bundle, ordinal)` pairs (sparse ordinals remain accepted on decode).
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

    /// Rejects evacuation entries for unknown or full-screen windows, matching `StateCheck.displays`.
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
            let floor = Split.minimumShare * (1 - Split.weightTolerance)
            var totalWeight = 0.0
            for child in children {
                guard child.weight.isFinite, child.weight >= floor, child.weight <= Double(Limit.maxWindows) else {
                    return false
                }
                totalWeight += child.weight
            }
            let expected = Double(children.count)
            guard totalWeight.isFinite, abs(totalWeight - expected) <= expected * Split.weightTolerance else {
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

    /// Rejects full-screen location weights that are non-finite or out of bounds; accepted weights
    /// up to `Limit.maxWindows` are clamped to `Split.maximumRestoredWeight` on reinsertion.
    private func validateFullScreenLocation(_ location: FullScreenLocationRecord) -> Bool {
        switch location {
        case .soleRoot:
            return true
        case let .split(_, _, _, anchorWindow, _, weight):
            guard weight.isFinite,
                  weight >= Split.minimumShare * (1 - Split.weightTolerance),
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
            // Bundleless windows keep `ordinal = 0` because fallback matching ignores them.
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
