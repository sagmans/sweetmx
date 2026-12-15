import Foundation
import WMCore

// Offline session snapshot validation and replay fuzzing for `wm-sim`.
//
// Proves that malformed, adversarial, or out-of-bounds JSON snapshots fail closed without crashing,
// and that every valid snapshot replays deterministically under same-boot, restarted-app, and
// cross-reboot conditions into a `WMState` that satisfies every invariant in `StateCheck.swift`.

enum SessionCheck {
    private enum Limit {
        static let maximumSteps = 1_000_000
        static let maxModelActionsPerSample = 28
    }

    private enum RuleFuzz {
        static let sameBootID = "boot-fuzz-1"
        static let rebootBootID = "boot-fuzz-2"
        static let freshBundleID = "com.example.freshpinned"
        static let windowIDOffset: UInt32 = 100
        static let siblingPIDOffset: Int32 = 77
        static let freshPID: Int32 = 99999
        static let fullScreenOdds = 4
        static let bundlePresenceOdds = 2
        static let ruleWorkspaceOdds = 4
    }

    private static let defaultDisplays = [
        DisplayScreen(id: DisplayID(1), frame: Rect(x: 0, y: 0, width: 1920, height: 1080)),
        DisplayScreen(id: DisplayID(2), frame: Rect(x: 1920, y: 0, width: 1440, height: 900)),
    ]

    private static let bundlePool: [String?] = [
        "com.example.editor",
        "com.example.terminal",
        "com.example.browser",
        "com.example.notes",
        nil,
    ]

    private static let invalidBootIDs = [
        "",
        "bad space",
        "bad/slash",
        "bad\nnewline",
        String(repeating: "a", count: SessionValidation.Limit.maxBootSessionIDBytes + 1),
    ]

    private static let invalidBundleIDs = [
        "",
        "bad bundle",
        "../escape",
        "com.example.bad\u{0007}",
        String(repeating: "b", count: SessionValidation.Limit.maxBundleIDBytes + 1),
    ]

    static func stepCount(_ text: String) -> Int? {
        Int(text).flatMap { (1 ... Limit.maximumSteps).contains($0) ? $0 : nil }
    }

    /// Verifies that a live fuzzer state round-trips through `WMSessionSnapshot` (JSON encode ->
    /// decode -> replay) identically on same-boot and safely across simulated reboot, and returns
    /// any failure description alongside the exact number of replays executed.
    static func verifyRoundTrip(
        state: WMState,
        generator: inout SeededGenerator
    ) -> (problem: String?, replays: Int) {
        let managed = state.orderedWindows
        var metadata: [SessionWindowMetadata] = []
        var liveSameBoot: [SessionLiveWindow] = []
        var liveReboot: [SessionLiveWindow] = []

        for (index, id) in managed.enumerated() {
            let pid = Int32(100 + (Int(id.rawValue) % 5))
            let bundle = bundlePool[Int(id.rawValue) % bundlePool.count]
            let isFS = state.isFullScreen(id)
            let display = state.displayID(of: id)
            metadata.append(SessionWindowMetadata(
                windowID: id,
                processID: pid,
                bundleIdentifier: bundle,
                originalFrame: Rect(x: 100, y: 100, width: 600, height: 400)
            ))
            liveSameBoot.append(SessionLiveWindow(
                id: id,
                processID: pid,
                bundleIdentifier: bundle,
                display: display,
                ruleWorkspace: nil,
                isFullScreen: isFS
            ))
            liveReboot.append(SessionLiveWindow(
                id: WindowID(UInt32(50000 + index + 1)),
                processID: Int32(9000 + (index % 4)),
                bundleIdentifier: bundle,
                display: display,
                ruleWorkspace: nil,
                isFullScreen: isFS
            ))
        }

        let captured = WMSessionSnapshot.capture(
            from: state,
            windows: metadata,
            bootSessionID: RuleFuzz.sameBootID
        )
        guard let encoded = captured.encode(), let decoded = WMSessionSnapshot.decode(from: encoded) else {
            return ("captured session snapshot failed encode/decode validation", 0)
        }
        guard let sameBoot = WMState.replaying(
            decoded,
            displays: state.primaryFirstDisplays,
            gaps: state.gaps,
            currentBootSessionID: RuleFuzz.sameBootID,
            liveWindows: liveSameBoot
        ) else {
            return ("same-boot replay failed on valid snapshot", 1)
        }
        if let violation = sameBoot.state.violations().first {
            return ("same-boot replay violated \(violation.rule.rawValue): \(violation.detail)", 1)
        }
        if Presentation(of: sameBoot.state) != Presentation(of: state) {
            return ("same-boot replay presentation differed from original state", 1)
        }
        if sameBoot.state.currentCoord != state.currentCoord || sameBoot.state.focusedDisplay != state.focusedDisplay {
            return ("same-boot replay lost active workspace or focused display", 1)
        }
        if sameBoot.state.fullScreenWindows != state.fullScreenWindows {
            return ("same-boot replay lost full-screen windows", 1)
        }

        // Cross-reboot replay with scrambled IDs/PIDs and dropped, primary-swapped, newly
        // connected Main Display, or mixed usable/unusable display inputs must still stay sound.
        let rebootDisplays = rebootDisplayTopology(from: state.primaryFirstDisplays, generator: &generator)
        guard let rebooted = WMState.replaying(
            decoded,
            displays: rebootDisplays,
            gaps: state.gaps,
            currentBootSessionID: RuleFuzz.rebootBootID,
            liveWindows: liveReboot
        ) else {
            return ("cross-reboot replay failed on valid snapshot", 2)
        }
        if let violation = rebooted.state.violations().first {
            return ("cross-reboot replay violated \(violation.rule.rawValue): \(violation.detail)", 2)
        }
        let unmatched = verifyUnmatchedRulePlacement(
            decoded: decoded,
            state: state,
            liveSameBoot: liveSameBoot,
            generator: &generator
        )
        return (unmatched.problem, 2 + unmatched.replays)
    }

    /// Synthesizes a cross-reboot display topology variation covering single-display fallback,
    /// primary swaps, newly connected Main Displays, and mixed usable/unusable screen inputs.
    private static func rebootDisplayTopology(
        from primaryFirst: [DisplayScreen],
        generator: inout SeededGenerator
    ) -> [DisplayScreen] {
        let highestID = primaryFirst.map(\.id.rawValue).max() ?? 1
        let freshPrimary = DisplayScreen(
            id: DisplayID(highestID + 10),
            frame: Rect(x: 0, y: 0, width: 2560, height: 1440)
        )
        let unusableScreen = DisplayScreen(
            id: DisplayID(highestID + 20),
            frame: Rect(x: 0, y: 0, width: 0, height: 0)
        )
        if primaryFirst.count > 1 {
            return switch generator.index(below: 5) {
            case 0: [primaryFirst[generator.index(below: primaryFirst.count)]]
            case 1: Array(primaryFirst.reversed())
            case 2: [freshPrimary, primaryFirst[0]]
            case 3: [unusableScreen] + primaryFirst
            default: primaryFirst
            }
        }
        return switch generator.index(below: 3) {
        case 0: [freshPrimary, primaryFirst[0]]
        case 1: [unusableScreen, primaryFirst[0]]
        default: primaryFirst
        }
    }

    /// One-time preflight proving `AppIdentity` ASCII case-folding, bundleless PID isolation, and
    /// fail-closed fallback for empty or invalid bundle strings.
    private static func verifyAppIdentity() -> String? {
        guard AppIdentity(bundleIdentifier: "com.example.App", processID: 1)
            == AppIdentity(bundleIdentifier: "COM.EXAMPLE.APP", processID: 2),
            AppIdentity(bundleIdentifier: nil, processID: 1)
            != AppIdentity(bundleIdentifier: nil, processID: 2),
            AppIdentity(bundleIdentifier: nil, processID: 1)
            == AppIdentity(bundleIdentifier: "", processID: 1),
            AppIdentity(bundleIdentifier: "invalid bundle id", processID: 1)
            == AppIdentity(bundleIdentifier: nil, processID: 1),
            AppIdentity(bundleIdentifier: "invalid bundle id", processID: 1)
            != AppIdentity(bundleIdentifier: "invalid bundle id", processID: 2)
        else {
            return "AppIdentity violated ASCII bundle folding or invalid/nil PID fallback rules"
        }
        return nil
    }

    /// Verifies workspace-first rule placement for unmatched live windows during
    /// `WMState.replaying`, exercising both active-workspace affinity hits and pin fallbacks.
    private static func verifyUnmatchedRulePlacement(
        decoded: WMSessionSnapshot,
        state: WMState,
        liveSameBoot: [SessionLiveWindow],
        generator: inout SeededGenerator
    ) -> (problem: String?, replays: Int) {
        let current = state.currentCoord
        let ruleCoord = state.alternateRuleWorkspace
        let newID = WindowID((state.orderedWindows.map(\.rawValue).max() ?? 0) + RuleFuzz.windowIDOffset)
        let activeWindows = Set(state.activeWorkspaceWindows)
        var replays = 0

        if let sibling = liveSameBoot.first(where: { activeWindows.contains($0.id) }) {
            let hitWindow = SessionLiveWindow(
                id: newID,
                processID: sibling.bundleIdentifier != nil ? sibling.processID + RuleFuzz.siblingPIDOffset : sibling.processID,
                bundleIdentifier: sibling.bundleIdentifier?.uppercased(),
                display: state.focusedDisplay,
                ruleWorkspace: ruleCoord,
                isFullScreen: generator.index(below: RuleFuzz.fullScreenOdds) == 0
            )
            replays += 1
            if let problem = assertUnmatchedPlacement(
                decoded: decoded,
                state: state,
                liveWindows: liveSameBoot + [hitWindow],
                window: hitWindow,
                expectedWorkspace: current
            ) {
                return ("unmatched rule hit failed: \(problem)", replays)
            }
        }

        let missBundle: String? = generator.index(below: RuleFuzz.bundlePresenceOdds) == 0 ? RuleFuzz.freshBundleID : nil
        let missWindow = SessionLiveWindow(
            id: newID,
            processID: RuleFuzz.freshPID,
            bundleIdentifier: missBundle,
            display: state.focusedDisplay,
            ruleWorkspace: ruleCoord,
            isFullScreen: generator.index(below: RuleFuzz.fullScreenOdds) == 0
        )
        replays += 1
        if let problem = assertUnmatchedPlacement(
            decoded: decoded,
            state: state,
            liveWindows: liveSameBoot + [missWindow],
            window: missWindow,
            expectedWorkspace: ruleCoord
        ) {
            return ("unmatched rule miss failed: \(problem)", replays)
        }
        return (nil, replays)
    }

    private static func assertUnmatchedPlacement(
        decoded: WMSessionSnapshot,
        state: WMState,
        liveWindows: [SessionLiveWindow],
        window: SessionLiveWindow,
        expectedWorkspace: Coord
    ) -> String? {
        guard let replayed = WMState.replaying(
            decoded,
            displays: state.primaryFirstDisplays,
            gaps: state.gaps,
            currentBootSessionID: RuleFuzz.sameBootID,
            liveWindows: liveWindows
        ) else {
            return "replay returned nil"
        }
        if let violation = replayed.state.violations().first {
            return "violated \(violation.rule.rawValue): \(violation.detail)"
        }
        let placedCoord = window.isFullScreen
            ? replayed.state.fullScreenWorkspace(of: window.id)
            : replayed.state.location(of: window.id)?.coord
        guard placedCoord == expectedWorkspace else {
            return "expected \(expectedWorkspace), got \(String(describing: placedCoord))"
        }
        return nil
    }

    /// Runs `steps` seeded valid + adversarial/malformed session snapshot tests.
    static func fuzz(steps: Int, seed: UInt64) throws(SimulatorFailure) -> String {
        if let problem = verifyAppIdentity() {
            throw SimulatorFailure(message: "session fuzz preflight failed: \(problem)", status: EX_SOFTWARE)
        }
        var generator = SeededGenerator(seed: seed)
        var accepted = 0
        var rejected = 0
        var replays = 0

        for step in 1 ... steps {
            switch generator.index(below: 4) {
            case 0:
                let raw = makeMalformedJSON(&generator)
                if let decoded = WMSessionSnapshot.decode(from: raw) {
                    accepted += 1
                    if let problem = checkReplaySoundness(decoded, generator: &generator) {
                        throw SimulatorFailure(
                            message: "session fuzz failed at step \(step) of \(steps), seed \(seed): \(problem)",
                            status: EX_SOFTWARE
                        )
                    }
                    replays += 1
                } else {
                    rejected += 1
                }
            case 1:
                let broken = makeBrokenSnapshot(&generator)
                if broken.isValid || broken.encode() != nil {
                    throw SimulatorFailure(
                        message: "session fuzz failed at step \(step) of \(steps), seed \(seed): broken snapshot was accepted",
                        status: EX_SOFTWARE
                    )
                }
                if WMState.replaying(
                    broken,
                    displays: defaultDisplays,
                    gaps: .none,
                    currentBootSessionID: "boot-1",
                    liveWindows: []
                ) != nil {
                    throw SimulatorFailure(
                        message: "session fuzz failed at step \(step) of \(steps), seed \(seed): broken snapshot replayed",
                        status: EX_SOFTWARE
                    )
                }
                rejected += 1
            default:
                let validState = makeRandomValidState(&generator)
                let roundTrip = verifyRoundTrip(state: validState, generator: &generator)
                if let problem = roundTrip.problem {
                    throw SimulatorFailure(
                        message: "session fuzz failed at step \(step) of \(steps), seed \(seed): \(problem)",
                        status: EX_SOFTWARE
                    )
                }
                accepted += 1
                replays += roundTrip.replays
            }
        }
        return "session fuzz ok: steps=\(steps) seed=\(seed) accepted=\(accepted) rejected=\(rejected) replays=\(replays)\n"
    }

    private static func checkReplaySoundness(
        _ snapshot: WMSessionSnapshot,
        generator: inout SeededGenerator
    ) -> String? {
        let displays = generator.index(below: 2) == 0 ? [defaultDisplays[0]] : defaultDisplays
        let bootID = generator.index(below: 2) == 0 ? snapshot.bootSessionID : "boot-other"
        let live = snapshot.windows.enumerated().compactMap { index, record -> SessionLiveWindow? in
            if generator.index(below: 4) == 0 {
                return nil
            }
            let ruleWorkspace: Coord? = generator.index(below: RuleFuzz.ruleWorkspaceOdds) == 0
                ? Coord(x: generator.index(below: 3), y: generator.index(below: 2))
                : nil
            return SessionLiveWindow(
                id: WindowID(record.windowID),
                processID: record.processID,
                bundleIdentifier: record.bundleIdentifier,
                display: displays[index % displays.count].id,
                ruleWorkspace: ruleWorkspace,
                isFullScreen: generator.index(below: 8) == 0
            )
        }
        guard let replayed = WMState.replaying(
            snapshot,
            displays: displays,
            gaps: .none,
            currentBootSessionID: bootID,
            liveWindows: live
        ) else {
            return "valid snapshot failed replay on usable displays"
        }
        if let violation = replayed.state.violations().first {
            return "replayed state violated \(violation.rule.rawValue): \(violation.detail)"
        }
        return nil
    }

    private static func makeRandomValidState(_ generator: inout SeededGenerator) -> WMState {
        let displays = generator.index(below: 2) == 0 ? [defaultDisplays[0]] : defaultDisplays
        var state = WMState(displays: displays, gaps: .none) ?? WMState(screen: defaultDisplays[0].frame)
        var nextWindow: UInt32 = 1
        var live: [WindowID] = []
        let actionCount = 1 + generator.index(below: Limit.maxModelActionsPerSample)

        for _ in 0 ..< actionCount {
            let input: Input
            switch generator.index(below: 12) {
            case 0, 1, 2:
                let id = WindowID(nextWindow)
                nextWindow += 1
                live.append(id)
                let coord = Coord(x: generator.index(below: 3), y: generator.index(below: 2))
                let display = displays[generator.index(below: displays.count)].id
                input = .event(.created(id, workspace: coord, display: display))
            case 3:
                input = .command(.split(generator.index(below: 2) == 0 ? .horizontal : .vertical))
            case 4:
                let dir = Direction.allCases[generator.index(below: Direction.allCases.count)]
                input = .command(.resize(dir, amount: 0.15))
            case 5:
                input = .command(.zoomIn)
            case 6:
                input = .command(.zoomOut)
            case 7:
                input = .command(.gotoWorkspace(Coord(x: generator.index(below: 3), y: generator.index(below: 2))))
            case 8:
                input = .command(.sendToWorkspace(Coord(x: generator.index(below: 3), y: generator.index(below: 2))))
            case 9:
                if let id = live.first {
                    input = .event(.enteredFullScreen(id))
                } else {
                    input = .command(.focusDisplay(.next))
                }
            case 10:
                if let id = live.last {
                    input = .event(.minimumSize(id, Size(width: 240, height: 180)))
                } else {
                    input = .command(.focusDisplay(.prev))
                }
            default:
                input = .command(.focusDisplay(.next))
            }
            state = reduce(state, input).state
        }
        return state
    }

    private static func snapshotFixture(
        version: Int = WMSessionSnapshot.currentVersion,
        bootSessionID: String? = "boot-1",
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
    }

    /// Generates structurally broken or out-of-bounds `WMSessionSnapshot` values covering every
    /// validation guard (version, IDs, weights, depth, references, metadata, non-finite values).
    private static func makeBrokenSnapshot(_ generator: inout SeededGenerator) -> WMSessionSnapshot {
        let kind = generator.index(below: 22)
        if kind < 8 {
            return makeBrokenTreeSnapshot(kind: kind, generator: &generator)
        }
        return makeBrokenMetadataSnapshot(kind: kind - 8, generator: &generator)
    }

    private static func makeBrokenTreeSnapshot(kind: Int, generator: inout SeededGenerator) -> WMSessionSnapshot {
        switch kind {
        case 0:
            return snapshotFixture(version: 99)
        case 1:
            return snapshotFixture(bootSessionID: invalidBootIDs[generator.index(below: invalidBootIDs.count)])
        case 2:
            return snapshotFixture(focusedDisplay: 0)
        case 3:
            let dupWindow = WMSessionSnapshot.NodeRecord(
                id: 0,
                axis: .horizontal,
                children: [.init(weight: 1, node: BrokenFixture.leaf1), .init(weight: 1, node: .init(id: 2, windowID: 1))]
            )
            return snapshotFixture(root: dupWindow, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1])
        case 4:
            let dupNode = WMSessionSnapshot.NodeRecord(
                id: 0,
                axis: .horizontal,
                children: [.init(weight: 1, node: BrokenFixture.leaf1), .init(weight: 1, node: .init(id: 1, windowID: 2))]
            )
            return snapshotFixture(root: dupNode, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1, BrokenFixture.meta2])
        case 5:
            return snapshotFixture(root: BrokenFixture.validSplit, viewRoot: 1, focus: 2, windows: [BrokenFixture.meta1, BrokenFixture.meta2])
        case 6:
            return snapshotFixture(root: BrokenFixture.validSplit, viewRoot: 0, focus: 0, windows: [BrokenFixture.meta1, BrokenFixture.meta2])
        default:
            let badWeight: Double = [0.0, -1.0, .nan, .infinity, 0.5][generator.index(below: 5)]
            let badSplit = WMSessionSnapshot.NodeRecord(
                id: 0,
                axis: .horizontal,
                children: [.init(weight: badWeight, node: BrokenFixture.leaf1), .init(weight: 1.0, node: BrokenFixture.leaf2)]
            )
            return snapshotFixture(root: badSplit, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1, BrokenFixture.meta2])
        }
    }

    private static func makeBrokenMetadataSnapshot(kind: Int, generator: inout SeededGenerator) -> WMSessionSnapshot {
        switch kind {
        case 0:
            let emptySplit = WMSessionSnapshot.NodeRecord(id: 0, axis: .horizontal, children: [])
            return snapshotFixture(root: emptySplit, viewRoot: 0, focus: 0)
        case 1:
            let slot = WMSessionSnapshot.FullScreenSlotRecord(windowID: 1, workspace: .origin, displayID: 1, location: .soleRoot)
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], fullScreenSlots: [slot])
        case 2:
            let badBundle = invalidBundleIDs[generator.index(below: invalidBundleIDs.count)]
            let badMeta = WMSessionSnapshot.WindowRecord(windowID: 1, processID: 100, bundleIdentifier: badBundle, ordinal: 0, originalFrame: nil)
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [badMeta])
        case 3:
            return snapshotFixture(root: BrokenFixture.leaf1)
        case 4:
            let badMeta = WMSessionSnapshot.WindowRecord(windowID: 1, processID: 0, bundleIdentifier: "com.example.a", ordinal: 0, originalFrame: Rect(x: .nan, y: 0, width: 10, height: 10))
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [badMeta])
        case 5:
            let deepLeafID = UInt64(WMSessionSnapshot.Limit.maxTreeDepth + 5)
            var node = WMSessionSnapshot.NodeRecord(id: deepLeafID, windowID: 1)
            for depth in (0 ... WMSessionSnapshot.Limit.maxTreeDepth).reversed() {
                node = WMSessionSnapshot.NodeRecord(id: UInt64(depth), axis: .horizontal, children: [.init(weight: 1.0, node: node)])
            }
            return snapshotFixture(root: node, viewRoot: 0, focus: deepLeafID, windows: [BrokenFixture.meta1])
        case 6:
            let badMin = WMSessionSnapshot.MinimumSizeRecord(windowID: 1, size: Size(width: 10, height: 10))
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], minimumSizes: [badMin])
        case 7:
            return snapshotFixture(primaryDisplay: 0, root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1])
        case 8:
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [99])
        case 9:
            return snapshotFixture(primaryDisplay: nil, root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [1])
        case 10:
            return snapshotFixture(root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [1, 1])
        case 11:
            return snapshotFixture(
                root: BrokenFixture.leaf1,
                windows: [BrokenFixture.meta1],
                evacuatedDisplays: [.init(windowID: 1, displayID: 2)],
                promotedSecondaryWindows: [1]
            )
        case 12:
            return snapshotFixture(primaryDisplay: 2, root: BrokenFixture.leaf1, windows: [BrokenFixture.meta1], promotedSecondaryWindows: [1])
        default:
            let dupOrd = WMSessionSnapshot.WindowRecord(windowID: 2, processID: 100, bundleIdentifier: "COM.EXAMPLE.A", ordinal: 0, originalFrame: nil)
            return snapshotFixture(root: BrokenFixture.validSplit, viewRoot: 0, focus: 1, windows: [BrokenFixture.meta1, dupOrd])
        }
    }

    private static func makeMalformedJSON(_ generator: inout SeededGenerator) -> Data {
        switch generator.index(below: 6) {
        case 0:
            return Data()
        case 1:
            return Data("{".utf8)
        case 2:
            return Data(repeating: UInt8(ascii: " "), count: WMSessionSnapshot.Limit.maxBytes + 1)
        case 3:
            return Data("{\"version\":1,\"currentCoord\":{\"x\":0,\"y\":0},\"focusedDisplay\":1,\"workspaces\":[{\"coord\":{\"x\":0,\"y\":0},\"displays\":[]}],\"windows\":[],\"evacuatedDisplays\":[],\"fullScreenSlots\":[],\"minimumSizes\":[]}".utf8)
        case 4:
            // Deeply nested JSON object beyond maxTreeDepth.
            let depth = 160
            let open = String(repeating: "{\"id\":1,\"content\":{\"split\":{\"axis\":\"horizontal\",\"children\":[{\"weight\":1,\"node\":", count: depth)
            let close = String(repeating: "}]}}}", count: depth)
            let payload = "{\"version\":1,\"currentCoord\":{\"x\":0,\"y\":0},\"focusedDisplay\":1,\"workspaces\":[{\"coord\":{\"x\":0,\"y\":0},\"displays\":[{\"displayID\":1,\"viewRoot\":1,\"focus\":1,\"root\":\(open){\"id\":999,\"content\":{\"window\":{\"_0\":1}}}\(close)}]}],\"windows\":[{\"windowID\":1,\"processID\":10,\"ordinal\":0}],\"evacuatedDisplays\":[],\"fullScreenSlots\":[],\"minimumSizes\":[]}"
            return Data(payload.utf8)
        default:
            var bytes: [UInt8] = []
            let count = 1 + generator.index(below: 64)
            bytes.reserveCapacity(count)
            for _ in 0 ..< count {
                bytes.append(UInt8(generator.index(below: 256)))
            }
            return Data(bytes)
        }
    }
}

extension WMState {
    /// Deterministic ordered list of every window currently belonging to `currentCoord` across all
    /// connected displays' trees plus native full-screen slots for `currentCoord`.
    var activeWorkspaceWindows: [WindowID] {
        let fullScreen = fullScreenWindows.filter { fullScreenWorkspace(of: $0) == currentCoord }
        return grid.cell(at: currentCoord).windows + fullScreen
    }

    /// A workspace coordinate guaranteed distinct from `currentCoord` without overflowing `Int`.
    var alternateRuleWorkspace: Coord {
        Coord(x: currentCoord.x == 0 ? 1 : 0, y: currentCoord.y)
    }
}
