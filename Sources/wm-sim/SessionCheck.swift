// Offline session snapshot validation and replay fuzzing driver for `wm-sim`.
//
// Proves that malformed, adversarial, or out-of-bounds JSON snapshots fail closed without crashing,
// and drives randomized valid-state round-trips through `SessionRoundTrip` so every accepted
// snapshot replays into a `WMState` satisfying `StateCheck.swift`.

import Foundation
import WMCore

/// Offline `WMSessionSnapshot` malformed-input and round-trip fuzzer for `wm-sim`.
enum SessionCheck {
    /// Bounds shaping the fuzz mix (25% malformed JSON, 25% broken snapshots, 50% valid round-trips)
    /// and deep-nesting stress inputs.
    private enum Limit {
        static let maximumSteps = 1_000_000
        static let maxModelActionsPerSample = 28
        static let stepVariantCount = 4
        static let displayChoiceOdds = 2
        static let axisChoiceOdds = 2
        static let workspaceXSpan = 3
        static let workspaceYSpan = 2
        static let resizeStep = 0.15
        static let sampleMinimumSize = Size(width: 240, height: 180)
        /// Exceeds `WMSessionSnapshot.Limit.maxTreeDepth` (128) so JSON decoding must reject deep trees safely.
        static let deepMalformedJSONDepth = 160
        static let maxRandomPayloadBytes = 64
        static let byteRange = 256
        static let deepTreeLeafOffset = 5
    }

    private enum SampleBoot {
        static let valid = "boot-1"
    }

    /// Boot IDs covering empty, whitespace, path separator, control char, and over-limit strings.
    private static let invalidBootIDs = [
        "",
        "bad space",
        "bad/slash",
        "bad\nnewline",
        String(repeating: "a", count: SessionValidation.Limit.maxBootSessionIDBytes + 1),
    ]

    /// Bundle IDs covering empty, space, traversal, control char, and over-limit strings.
    private static let invalidBundleIDs = [
        "",
        "bad bundle",
        "../escape",
        "com.example.bad\u{0007}",
        String(repeating: "b", count: SessionValidation.Limit.maxBundleIDBytes + 1),
    ]

    /// Zero, negative, non-finite, and sum-imbalanced (`0.5` paired with `1.0`) weights rejected by validation.
    private static let badWeights: [Double] = [0.0, -1.0, .nan, .infinity, 0.5]

    /// Parses a bounded session fuzz step count; nil outside `1 ... Limit.maximumSteps`.
    static func stepCount(_ text: String) -> Int? {
        Int(text).flatMap { (1 ... Limit.maximumSteps).contains($0) ? $0 : nil }
    }

    /// Runs `AppIdentity` preflight checks, then executes `steps` seeded malformed, broken, and valid round-trip tests.
    static func fuzz(steps: Int, seed: UInt64) throws(SimulatorFailure) -> String {
        if let problem = SessionRoundTrip.verifyAppIdentity() {
            throw SimulatorFailure(message: "session fuzz preflight failed: \(problem)", status: EX_SOFTWARE)
        }
        var generator = SeededGenerator(seed: seed)
        var counts = FuzzCounts()

        for step in 1 ... steps {
            let problem = switch generator.index(below: Limit.stepVariantCount) {
            case 0:
                runMalformedJSONStep(&generator, counts: &counts)
            case 1:
                runBrokenSnapshotStep(&generator, counts: &counts)
            default:
                runValidRoundTripStep(&generator, counts: &counts)
            }
            if let problem {
                throw SimulatorFailure(
                    message: "session fuzz failed at step \(step) of \(steps), seed \(seed): \(problem)",
                    status: EX_SOFTWARE
                )
            }
        }
        return "session fuzz ok: steps=\(steps) seed=\(seed) accepted=\(counts.accepted) rejected=\(counts.rejected) replays=\(counts.replays)\n"
    }

    /// Tallies printed at completion so runs confirm both rejection and replay paths fired.
    private struct FuzzCounts {
        var accepted = 0
        var rejected = 0
        var replays = 0
    }

    /// Feeds corrupt/oversized/deep JSON; any payload decoded unexpectedly must still replay soundly.
    private static func runMalformedJSONStep(
        _ generator: inout SeededGenerator,
        counts: inout FuzzCounts
    ) -> String? {
        let raw = makeMalformedJSON(&generator)
        guard let decoded = WMSessionSnapshot.decode(from: raw) else {
            counts.rejected += 1
            return nil
        }
        counts.accepted += 1
        if let problem = SessionRoundTrip.checkReplaySoundness(decoded, generator: &generator) {
            return problem
        }
        counts.replays += 1
        return nil
    }

    /// Proves every structurally invalid snapshot fails `isValid`, `encode()`, and `WMState.replaying`.
    private static func runBrokenSnapshotStep(
        _ generator: inout SeededGenerator,
        counts: inout FuzzCounts
    ) -> String? {
        let broken = makeBrokenSnapshot(&generator)
        if broken.isValid || broken.encode() != nil {
            return "broken snapshot was accepted"
        }
        if WMState.replaying(
            broken,
            displays: SessionRoundTrip.defaultDisplays,
            gaps: .none,
            currentBootSessionID: SampleBoot.valid,
            liveWindows: []
        ) != nil {
            return "broken snapshot replayed"
        }
        counts.rejected += 1
        return nil
    }

    /// Generates a reachable randomized `WMState` and validates same-boot fidelity plus cross-reboot soundness.
    private static func runValidRoundTripStep(
        _ generator: inout SeededGenerator,
        counts: inout FuzzCounts
    ) -> String? {
        let validState = makeRandomValidState(&generator)
        let roundTrip = SessionRoundTrip.verifyRoundTrip(state: validState, generator: &generator)
        if let problem = roundTrip.problem {
            return problem
        }
        counts.accepted += 1
        counts.replays += roundTrip.replays
        return nil
    }

    // MARK: - Random Valid State Generator

    private struct RandomStateContext {
        let displays: [DisplayScreen]
        var nextWindow: UInt32 = 1
        var live: [WindowID] = []
    }

    private typealias StateActionBuilder = @Sendable (inout RandomStateContext, inout SeededGenerator) -> Input

    /// Weighted action dispatch table (3 create slots + 9 layout/lifecycle commands) matching the
    /// original 12-way distribution without a high-complexity switch.
    private static let randomStateActions: [StateActionBuilder] = [
        makeCreateInput,
        makeCreateInput,
        makeCreateInput,
        makeSplitInput,
        makeResizeInput,
        { _, _ in .command(.zoomIn) },
        { _, _ in .command(.zoomOut) },
        makeGotoInput,
        makeSendInput,
        makeFullScreenInput,
        makeMinimumSizeInput,
        { _, _ in .command(.focusDisplay(.next)) },
    ]

    private static func makeRandomValidState(_ generator: inout SeededGenerator) -> WMState {
        let allDisplays = SessionRoundTrip.defaultDisplays
        let displays = generator.index(below: Limit.displayChoiceOdds) == 0 ? [allDisplays[0]] : allDisplays
        var state = WMState(displays: displays, gaps: .none) ?? WMState(screen: allDisplays[0].frame)
        var context = RandomStateContext(displays: displays)
        let actionCount = 1 + generator.index(below: Limit.maxModelActionsPerSample)

        for _ in 0 ..< actionCount {
            let builder = randomStateActions[generator.index(below: randomStateActions.count)]
            state = reduce(state, builder(&context, &generator)).state
        }
        return state
    }

    private static func makeCreateInput(_ context: inout RandomStateContext, _ generator: inout SeededGenerator) -> Input {
        let id = WindowID(context.nextWindow)
        context.nextWindow += 1
        context.live.append(id)
        let coord = randomWorkspaceCoord(&generator)
        let display = context.displays[generator.index(below: context.displays.count)].id
        return .event(.created(id, workspace: coord, display: display))
    }

    private static func makeSplitInput(_: inout RandomStateContext, _ generator: inout SeededGenerator) -> Input {
        .command(.split(generator.index(below: Limit.axisChoiceOdds) == 0 ? .horizontal : .vertical))
    }

    private static func makeResizeInput(_: inout RandomStateContext, _ generator: inout SeededGenerator) -> Input {
        let direction = Direction.allCases[generator.index(below: Direction.allCases.count)]
        return .command(.resize(direction, amount: Limit.resizeStep))
    }

    private static func makeGotoInput(_: inout RandomStateContext, _ generator: inout SeededGenerator) -> Input {
        .command(.gotoWorkspace(randomWorkspaceCoord(&generator)))
    }

    private static func makeSendInput(_: inout RandomStateContext, _ generator: inout SeededGenerator) -> Input {
        .command(.sendToWorkspace(randomWorkspaceCoord(&generator)))
    }

    private static func makeFullScreenInput(_ context: inout RandomStateContext, _: inout SeededGenerator) -> Input {
        context.live.first.map { .event(.enteredFullScreen($0)) } ?? .command(.focusDisplay(.next))
    }

    private static func makeMinimumSizeInput(_ context: inout RandomStateContext, _: inout SeededGenerator) -> Input {
        context.live.last.map { .event(.minimumSize($0, Limit.sampleMinimumSize)) } ?? .command(.focusDisplay(.prev))
    }

    private static func randomWorkspaceCoord(_ generator: inout SeededGenerator) -> Coord {
        Coord(
            x: generator.index(below: Limit.workspaceXSpan),
            y: generator.index(below: Limit.workspaceYSpan)
        )
    }

    // MARK: - Broken Snapshot Fixtures

    private static func snapshotFixture(
        version: Int = WMSessionSnapshot.currentVersion,
        bootSessionID: String? = SampleBoot.valid,
        primaryDisplay: UInt32? = 1,
        focusedDisplay: UInt32 = 1,
        root: WMSessionSnapshot.NodeRecord? = nil,
        viewRoot: UInt64 = 1,
        focus: UInt64 = 1,
        windows: [WMSessionSnapshot.WindowRecord] = [],
        evacuatedDisplays: [WMSessionSnapshot.EvacuatedDisplayRecord] = [],
        promotedSecondaryWindows: [UInt32] = [],
        fullScreenSlots: [WMSessionSnapshot.FullScreenSlotRecord] = [],
        minimumSizes: [WMSessionSnapshot.MinimumSizeRecord] = []
    ) -> WMSessionSnapshot {
        let workspaces: [WMSessionSnapshot.WorkspaceCellRecord] = root.map { node in
            [.init(coord: .origin, displays: [.init(displayID: 1, root: node, viewRoot: viewRoot, focus: focus)])]
        } ?? []
        return WMSessionSnapshot(
            version: version,
            bootSessionID: bootSessionID,
            currentCoord: .origin,
            primaryDisplay: primaryDisplay,
            focusedDisplay: focusedDisplay,
            workspaces: workspaces,
            windows: windows,
            evacuatedDisplays: evacuatedDisplays,
            promotedSecondaryWindows: promotedSecondaryWindows,
            fullScreenSlots: fullScreenSlots,
            minimumSizes: minimumSizes
        )
    }

    /// Shared fixture fragments for building invalid snapshots targeting one validation guard at a time.
    private enum BrokenFixture {
        static let leaf1 = WMSessionSnapshot.NodeRecord(id: 1, windowID: 1)
        static let leaf2 = WMSessionSnapshot.NodeRecord(id: 2, windowID: 2)
        static let validSplit = WMSessionSnapshot.NodeRecord(
            id: 0,
            axis: .horizontal,
            children: [.init(weight: 1.0, node: leaf1), .init(weight: 1.0, node: leaf2)]
        )
        static let meta1 = WMSessionSnapshot.WindowRecord(windowID: 1, processID: 100, bundleIdentifier: "com.example.a", ordinal: 0, originalFrame: nil)
        static let meta2 = WMSessionSnapshot.WindowRecord(windowID: 2, processID: 100, bundleIdentifier: "com.example.a", ordinal: 1, originalFrame: nil)

        static let duplicateWindowSplit = WMSessionSnapshot.NodeRecord(
            id: 0,
            axis: .horizontal,
            children: [.init(weight: 1, node: leaf1), .init(weight: 1, node: .init(id: 2, windowID: 1))]
        )
        static let duplicateNodeSplit = WMSessionSnapshot.NodeRecord(
            id: 0,
            axis: .horizontal,
            children: [.init(weight: 1, node: leaf1), .init(weight: 1, node: .init(id: 1, windowID: 2))]
        )
        static let emptySplit = WMSessionSnapshot.NodeRecord(id: 0, axis: .horizontal, children: [])
        static let deepTreeSnapshot: WMSessionSnapshot = {
            let deepLeafID = UInt64(WMSessionSnapshot.Limit.maxTreeDepth + Limit.deepTreeLeafOffset)
            var node = WMSessionSnapshot.NodeRecord(id: deepLeafID, windowID: 1)
            for depth in (0 ... WMSessionSnapshot.Limit.maxTreeDepth).reversed() {
                node = WMSessionSnapshot.NodeRecord(id: UInt64(depth), axis: .horizontal, children: [.init(weight: 1.0, node: node)])
            }
            return snapshotFixture(root: node, viewRoot: 0, focus: deepLeafID, windows: [meta1])
        }()
    }

    private typealias BrokenSnapshotBuilder = @Sendable (inout SeededGenerator) -> WMSessionSnapshot

    /// Covers every snapshot invariant guard: schema version, boot/bundle IDs, zero display IDs,
    /// duplicate window/node IDs, invalid viewRoot/focus, bad weights, empty splits, full-screen overlap,
    /// missing or non-finite metadata, excess tree depth, minimum-size bounds, promoted-secondary rules,
    /// and case-insensitive duplicate ordinals.
    private static let brokenSnapshotBuilders: [BrokenSnapshotBuilder] = [
        { _ in snapshotFixture(version: 99) },
        { generator in snapshotFixture(bootSessionID: invalidBootIDs[generator.index(below: invalidBootIDs.count)]) },
        { _ in snapshotFixture(focusedDisplay: 0) },
        { _ in snapshotFixture(root: BrokenFixture.duplicateWindowSplit, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1]) },
        { _ in snapshotFixture(root: BrokenFixture.duplicateNodeSplit, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1, BrokenFixture.meta2]) },
        { _ in snapshotFixture(root: BrokenFixture.validSplit, viewRoot: 1, focus: 2, windows: [BrokenFixture.meta1, BrokenFixture.meta2]) },
        { _ in snapshotFixture(root: BrokenFixture.validSplit, viewRoot: 0, focus: 0, windows: [BrokenFixture.meta1, BrokenFixture.meta2]) },
        makeBadWeightSnapshot,
        { _ in snapshotFixture(root: BrokenFixture.emptySplit, viewRoot: 0, focus: 0) },
        { _ in
            let slot = WMSessionSnapshot.FullScreenSlotRecord(windowID: 1, workspace: .origin, displayID: 1, location: .soleRoot)
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], fullScreenSlots: [slot])
        },
        makeInvalidBundleSnapshot,
        { _ in snapshotFixture(root: BrokenFixture.leaf1) },
        { _ in
            let badMeta = WMSessionSnapshot.WindowRecord(windowID: 1, processID: 0, bundleIdentifier: "com.example.a", ordinal: 0, originalFrame: Rect(x: .nan, y: 0, width: 10, height: 10))
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [badMeta])
        },
        { _ in BrokenFixture.deepTreeSnapshot },
        { _ in
            let badMin = WMSessionSnapshot.MinimumSizeRecord(windowID: 1, size: Size(width: 10, height: 10))
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], minimumSizes: [badMin])
        },
        { _ in snapshotFixture(primaryDisplay: 0, root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1]) },
        { _ in snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [99]) },
        { _ in snapshotFixture(primaryDisplay: nil, root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [1]) },
        { _ in snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [1, 1]) },
        { _ in
            snapshotFixture(
                root: BrokenFixture.leaf1,
                windows: [BrokenFixture.meta1],
                evacuatedDisplays: [.init(windowID: 1, displayID: 2)],
                promotedSecondaryWindows: [1]
            )
        },
        { _ in snapshotFixture(primaryDisplay: 2, root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [1]) },
        { _ in
            let dupOrd = WMSessionSnapshot.WindowRecord(windowID: 2, processID: 100, bundleIdentifier: "COM.EXAMPLE.A", ordinal: 0, originalFrame: nil)
            return snapshotFixture(root: BrokenFixture.validSplit, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1, dupOrd])
        },
    ]

    /// Generates structurally broken or out-of-bounds `WMSessionSnapshot` values covering every
    /// validation guard (version, IDs, weights, depth, references, metadata, non-finite values).
    private static func makeBrokenSnapshot(_ generator: inout SeededGenerator) -> WMSessionSnapshot {
        let kind = generator.index(below: brokenSnapshotBuilders.count)
        return brokenSnapshotBuilders[kind](&generator)
    }

    private static func makeBadWeightSnapshot(_ generator: inout SeededGenerator) -> WMSessionSnapshot {
        let badWeight = badWeights[generator.index(below: badWeights.count)]
        let badSplit = WMSessionSnapshot.NodeRecord(
            id: 0,
            axis: .horizontal,
            children: [.init(weight: badWeight, node: BrokenFixture.leaf1), .init(weight: 1.0, node: BrokenFixture.leaf2)]
        )
        return snapshotFixture(root: badSplit, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1, BrokenFixture.meta2])
    }

    private static func makeInvalidBundleSnapshot(_ generator: inout SeededGenerator) -> WMSessionSnapshot {
        let badBundle = invalidBundleIDs[generator.index(below: invalidBundleIDs.count)]
        let badMeta = WMSessionSnapshot.WindowRecord(windowID: 1, processID: 100, bundleIdentifier: badBundle, ordinal: 0, originalFrame: nil)
        return snapshotFixture(root: BrokenFixture.leaf1, windows: [badMeta])
    }

    // MARK: - Malformed JSON Generator

    private typealias MalformedJSONBuilder = @Sendable (inout SeededGenerator) -> Data

    /// Structurally valid JSON carrying a workspace entry whose `displays` array is empty.
    private static let emptyDisplaysJSON = Data(
        "{\"version\":1,\"currentCoord\":{\"x\":0,\"y\":0},\"focusedDisplay\":1,\"workspaces\":[{\"coord\":{\"x\":0,\"y\":0},\"displays\":[]}],\"windows\":[],\"evacuatedDisplays\":[],\"fullScreenSlots\":[],\"minimumSizes\":[]}".utf8
    )

    /// Valid JSON shape nested past `maxTreeDepth` (and reusing `id: 1`) to test bounded decoding.
    private static let deeplyNestedJSON: Data = {
        let open = String(repeating: "{\"id\":1,\"content\":{\"split\":{\"axis\":\"horizontal\",\"children\":[{\"weight\":1,\"node\":", count: Limit.deepMalformedJSONDepth)
        let close = String(repeating: "}]}}}", count: Limit.deepMalformedJSONDepth)
        let payload = "{\"version\":1,\"currentCoord\":{\"x\":0,\"y\":0},\"focusedDisplay\":1,\"workspaces\":[{\"coord\":{\"x\":0,\"y\":0},\"displays\":[{\"displayID\":1,\"viewRoot\":1,\"focus\":1,\"root\":\(open){\"id\":999,\"content\":{\"window\":{\"_0\":1}}}\(close)}]}],\"windows\":[{\"windowID\":1,\"processID\":10,\"ordinal\":0}],\"evacuatedDisplays\":[],\"fullScreenSlots\":[],\"minimumSizes\":[]}"
        return Data(payload.utf8)
    }()

    private static let malformedJSONBuilders: [MalformedJSONBuilder] = [
        { _ in Data() },
        { _ in Data("{".utf8) },
        { _ in Data(repeating: UInt8(ascii: " "), count: WMSessionSnapshot.Limit.maxBytes + 1) },
        { _ in emptyDisplaysJSON },
        { _ in deeplyNestedJSON },
        makeRandomBytePayload,
    ]

    private static func makeMalformedJSON(_ generator: inout SeededGenerator) -> Data {
        malformedJSONBuilders[generator.index(below: malformedJSONBuilders.count)](&generator)
    }

    private static func makeRandomBytePayload(_ generator: inout SeededGenerator) -> Data {
        let count = 1 + generator.index(below: Limit.maxRandomPayloadBytes)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        for _ in 0 ..< count {
            bytes.append(UInt8(generator.index(below: Limit.byteRange)))
        }
        return Data(bytes)
    }
}
