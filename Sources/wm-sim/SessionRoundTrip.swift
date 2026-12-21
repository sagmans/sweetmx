// Shared session snapshot round-trip and replay soundness oracle for `wm-sim`.
//
// Used by both `Fuzzer` (periodic round-trips during `--fuzz`) and `SessionCheck` (`--fuzz-session`),
// keeping both fuzzers acyclic while exercising same-boot, cross-reboot, and unmatched rule
// placement invariants against `WMState.violations()`.

import Foundation
import WMCore

/// Shared encode/decode/replay soundness oracle used by both `Fuzzer` and `SessionCheck`.
enum SessionRoundTrip {
    /// Deterministic ID/PID offsets and probabilities keeping same-boot, reboot, and sibling checks disjoint.
    private enum Fuzz {
        static let sameBootID = "boot-fuzz-1"
        static let rebootBootID = "boot-fuzz-2"
        static let otherBootID = "boot-other"
        static let freshBundleID = "com.example.freshpinned"
        static let windowIDOffset: UInt32 = 100
        static let siblingPIDOffset: Int32 = 77
        static let freshPID: Int32 = 99999
        static let sameBootPIDBase = 100
        static let sameBootPIDCycle = 5
        static let rebootWindowBase = 50000
        static let rebootPIDBase = 9000
        static let rebootPIDCycle = 4
        static let fullScreenOdds = 4
        static let bundlePresenceOdds = 2
        static let ruleWorkspaceOdds = 4
        static let dropWindowOdds = 4
        static let replayFullScreenOdds = 8
        static let displayChoiceOdds = 2
        static let ruleXSpan = 3
        static let ruleYSpan = 2
        static let freshDisplayIDOffset: UInt32 = 10
        static let unusableDisplayIDOffset: UInt32 = 20
        static let multiDisplayTopologyVariants = 5
        static let singleDisplayTopologyVariants = 3
        static let sampleOriginalFrame = Rect(x: 100, y: 100, width: 600, height: 400)
        static let freshPrimaryFrame = Rect(x: 0, y: 0, width: 2560, height: 1440)
        static let unusableFrame = Rect(x: 0, y: 0, width: 0, height: 0)
    }

    /// Baseline two-monitor layout modeling a primary display plus a right-hand secondary.
    static let defaultDisplays = [
        DisplayScreen(id: DisplayID(1), frame: Rect(x: 0, y: 0, width: 1920, height: 1080)),
        DisplayScreen(id: DisplayID(2), frame: Rect(x: 1920, y: 0, width: 1440, height: 900)),
    ]

    /// Includes `nil` so bundleless PID-only matching is exercised alongside bundle-ID matching.
    private static let bundlePool: [String?] = [
        "com.example.editor",
        "com.example.terminal",
        "com.example.browser",
        "com.example.notes",
        nil,
    ]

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
            let pid = Int32(Fuzz.sameBootPIDBase + (Int(id.rawValue) % Fuzz.sameBootPIDCycle))
            let bundle = bundlePool[Int(id.rawValue) % bundlePool.count]
            let isFS = state.isFullScreen(id)
            let display = state.displayID(of: id)
            metadata.append(SessionWindowMetadata(
                windowID: id,
                processID: pid,
                bundleIdentifier: bundle,
                originalFrame: Fuzz.sampleOriginalFrame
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
                id: WindowID(UInt32(Fuzz.rebootWindowBase + index + 1)),
                processID: Int32(Fuzz.rebootPIDBase + (index % Fuzz.rebootPIDCycle)),
                bundleIdentifier: bundle,
                display: display,
                ruleWorkspace: nil,
                isFullScreen: isFS
            ))
        }

        let captured = WMSessionSnapshot.capture(
            from: state,
            windows: metadata,
            bootSessionID: Fuzz.sameBootID
        )
        guard let encoded = captured.encode(), let decoded = WMSessionSnapshot.decode(from: encoded) else {
            return ("captured session snapshot failed encode/decode validation", 0)
        }
        guard let sameBoot = WMState.replaying(
            decoded,
            displays: state.primaryFirstDisplays,
            gaps: state.gaps,
            currentBootSessionID: Fuzz.sameBootID,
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
            currentBootSessionID: Fuzz.rebootBootID,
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
        let deferred = verifyDeferredSession(
            decoded: decoded,
            state: state,
            liveSameBoot: liveSameBoot,
            metadata: metadata,
            generator: &generator
        )
        return (unmatched.problem ?? deferred.problem, 2 + unmatched.replays + deferred.replays)
    }

    /// One-time preflight proving `AppIdentity` ASCII case-folding, bundleless PID isolation, and
    /// fail-closed fallback for empty or invalid bundle strings.
    static func verifyAppIdentity() -> String? {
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

    /// Replays an accepted snapshot against randomized display subsets, boot sessions, dropped
    /// windows, and rule workspaces, verifying every resulting `WMState` invariant holds.
    static func checkReplaySoundness(
        _ snapshot: WMSessionSnapshot,
        generator: inout SeededGenerator
    ) -> String? {
        let displays = generator.index(below: Fuzz.displayChoiceOdds) == 0 ? [defaultDisplays[0]] : defaultDisplays
        let bootID = generator.index(below: Fuzz.displayChoiceOdds) == 0 ? snapshot.bootSessionID : Fuzz.otherBootID
        let live = snapshot.windows.enumerated().compactMap { index, record -> SessionLiveWindow? in
            if generator.index(below: Fuzz.dropWindowOdds) == 0 {
                return nil
            }
            let ruleWorkspace: Coord? = generator.index(below: Fuzz.ruleWorkspaceOdds) == 0
                ? Coord(x: generator.index(below: Fuzz.ruleXSpan), y: generator.index(below: Fuzz.ruleYSpan))
                : nil
            return SessionLiveWindow(
                id: WindowID(record.windowID),
                processID: record.processID,
                bundleIdentifier: record.bundleIdentifier,
                display: displays[index % displays.count].id,
                ruleWorkspace: ruleWorkspace,
                isFullScreen: generator.index(below: Fuzz.replayFullScreenOdds) == 0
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

    /// Synthesizes a cross-reboot display topology variation covering single-display fallback,
    /// primary swaps, newly connected Main Displays, and mixed usable/unusable screen inputs.
    private static func rebootDisplayTopology(
        from primaryFirst: [DisplayScreen],
        generator: inout SeededGenerator
    ) -> [DisplayScreen] {
        let highestID = primaryFirst.map(\.id.rawValue).max() ?? 1
        let freshPrimary = DisplayScreen(
            id: DisplayID(highestID + Fuzz.freshDisplayIDOffset),
            frame: Fuzz.freshPrimaryFrame
        )
        let unusableScreen = DisplayScreen(
            id: DisplayID(highestID + Fuzz.unusableDisplayIDOffset),
            frame: Fuzz.unusableFrame
        )
        if primaryFirst.count > 1 {
            return switch generator.index(below: Fuzz.multiDisplayTopologyVariants) {
            case 0: [primaryFirst[generator.index(below: primaryFirst.count)]]
            case 1: Array(primaryFirst.reversed())
            case 2: [freshPrimary, primaryFirst[0]]
            case 3: [unusableScreen] + primaryFirst
            default: primaryFirst
            }
        }
        return switch generator.index(below: Fuzz.singleDisplayTopologyVariants) {
        case 0: [freshPrimary, primaryFirst[0]]
        case 1: [unusableScreen, primaryFirst[0]]
        default: primaryFirst
        }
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
        let newID = WindowID((state.orderedWindows.map(\.rawValue).max() ?? 0) + Fuzz.windowIDOffset)
        let activeWindows = Set(state.activeWorkspaceWindows)
        var replays = 0

        if let sibling = liveSameBoot.first(where: { activeWindows.contains($0.id) }) {
            let hitWindow = SessionLiveWindow(
                id: newID,
                // Shift PID when bundled to prove bundle matching crosses PIDs; uppercase to exercise ASCII case folding.
                processID: sibling.bundleIdentifier != nil ? sibling.processID + Fuzz.siblingPIDOffset : sibling.processID,
                bundleIdentifier: sibling.bundleIdentifier?.uppercased(),
                display: state.focusedDisplay,
                ruleWorkspace: ruleCoord,
                isFullScreen: generator.index(below: Fuzz.fullScreenOdds) == 0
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

        let missBundle: String? = generator.index(below: Fuzz.bundlePresenceOdds) == 0 ? Fuzz.freshBundleID : nil
        let missWindow = SessionLiveWindow(
            id: newID,
            processID: Fuzz.freshPID,
            bundleIdentifier: missBundle,
            display: state.focusedDisplay,
            ruleWorkspace: ruleCoord,
            isFullScreen: generator.index(below: Fuzz.fullScreenOdds) == 0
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

    /// Replays `liveWindows` and verifies state invariants plus the exact workspace coordinate of `window`.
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
            currentBootSessionID: Fuzz.sameBootID,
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

    /// Shared inputs passed across the deferred-session fuzz helpers.
    private struct DeferredFuzzContext {
        let decoded: WMSessionSnapshot
        let state: WMState
        let liveSameBoot: [SessionLiveWindow]
        let initialLive: [SessionLiveWindow]
        let initialMeta: [SessionWindowMetadata]
        let editedMode: Bool
    }

    /// Exercises `DeferredSession` across repeated persistence merges, both navigation-only and
    /// user-edited multi-wave restores, and closed-window pruning.
    private static func verifyDeferredSession(
        decoded: WMSessionSnapshot,
        state: WMState,
        liveSameBoot: [SessionLiveWindow],
        metadata: [SessionWindowMetadata],
        generator: inout SeededGenerator
    ) -> (problem: String?, replays: Int) {
        guard liveSameBoot.count >= 2 else { return (nil, 0) }
        let splitIndex = 1 + generator.index(below: liveSameBoot.count - 1)
        let initialLive = Array(liveSameBoot[..<splitIndex])
        let pendingLive = Array(liveSameBoot[splitIndex...])
        let pendingMap = Dictionary(uniqueKeysWithValues: pendingLive.map { ($0.id, $0.processID) })
        let metaByID = Dictionary(uniqueKeysWithValues: metadata.map { ($0.windowID, $0) })

        guard let initial = WMState.replaying(
                  decoded,
                  displays: state.primaryFirstDisplays,
                  gaps: state.gaps,
                  currentBootSessionID: Fuzz.sameBootID,
                  liveWindows: initialLive
              ),
              var deferred = DeferredSession(snapshot: decoded, isSameBoot: true, pendingWindows: pendingMap)
        else {
            return ("failed to initialize deferred session from valid snapshot", 1)
        }

        let editedMode = generator.index(below: 2) == 1
        var currentState = initial.state
        if editedMode {
            deferred.markUserEdited()
            currentState = reduce(currentState, .command(.split(.vertical))).state
        }

        let initialMeta = initialLive.compactMap { metaByID[$0.id] }
        let context = DeferredFuzzContext(
            decoded: decoded,
            state: state,
            liveSameBoot: liveSameBoot,
            initialLive: initialLive,
            initialMeta: initialMeta,
            editedMode: editedMode
        )
        guard let persisted = deferred.mergedSnapshotForPersistence(
                  liveState: currentState,
                  liveMetadata: initialMeta,
                  liveDisplays: state.primaryFirstDisplays,
                  bootSessionID: Fuzz.sameBootID
              ),
              let encoded = persisted.encode(),
              let reloaded = WMSessionSnapshot.decode(from: encoded)
        else {
            return ("deferred mergedSnapshotForPersistence produced nil or invalid snapshot", 1)
        }
        guard reloaded.windows.count >= pendingLive.count else {
            return ("deferred mergedSnapshotForPersistence dropped pending windows", 1)
        }
        if let problem = verifyDeferredBootMismatch(deferred: deferred, currentState: currentState, pendingLive: pendingLive, context: context) {
            return (problem, 1)
        }

        var appearing = pendingLive
        if generator.index(below: 2) == 0, appearing.count > 1 {
            let dropped = appearing.removeLast()
            deferred.pruneClosed { id, pid in id != dropped.id || pid != dropped.processID }
        }
        if editedMode, let problem = verifyDeferredOverlap(deferred: deferred, currentState: currentState, appearing: appearing, context: context) {
            return (problem, 1)
        }
        return verifyDeferredRestore(deferred: &deferred, currentState: &currentState, appearing: appearing, context: context)
    }

    private static func verifyDeferredBootMismatch(
        deferred: DeferredSession,
        currentState: WMState,
        pendingLive: [SessionLiveWindow],
        context: DeferredFuzzContext
    ) -> String? {
        var checkDeferred = deferred
        var mismatchedRestoreState = currentState
        let mismatchOutcome = checkDeferred.restore(
            appearing: pendingLive,
            allLive: context.liveSameBoot,
            into: &mismatchedRestoreState,
            environment: DeferredSession.ReplayEnvironment(
                displays: context.state.primaryFirstDisplays,
                gaps: context.state.gaps,
                currentBootSessionID: Fuzz.otherBootID
            )
        )
        if mismatchOutcome.didRestore {
            return "deferred restore accepted mismatched boot session ID"
        }
        if let mismatchedPersist = deferred.mergedSnapshotForPersistence(
               liveState: currentState,
               liveMetadata: context.initialMeta,
               liveDisplays: context.state.primaryFirstDisplays,
               bootSessionID: Fuzz.otherBootID
           ),
           mismatchedPersist.windows.count != context.initialMeta.count
        {
            return "deferred persistence merge used pending entries across mismatched boot ID"
        }
        return nil
    }

    private static func verifyDeferredOverlap(
        deferred: DeferredSession,
        currentState: WMState,
        appearing: [SessionLiveWindow],
        context: DeferredFuzzContext
    ) -> String? {
        guard let existingLive = context.initialLive.first(where: { currentState.location(of: $0.id) != nil || currentState.isFullScreen($0.id) }) else {
            return nil
        }
        var overlapPending = deferred.pendingWindows
        overlapPending[existingLive.id] = existingLive.processID
        guard var overlapDeferred = DeferredSession(snapshot: context.decoded, isSameBoot: true, pendingWindows: overlapPending) else {
            return nil
        }
        overlapDeferred.markUserEdited()
        var overlapState = currentState
        let beforePending = overlapDeferred.pendingWindows
        let overlapOutcome = overlapDeferred.restore(
            appearing: [existingLive] + appearing,
            allLive: context.liveSameBoot,
            into: &overlapState,
            environment: DeferredSession.ReplayEnvironment(
                displays: context.state.primaryFirstDisplays,
                gaps: context.state.gaps,
                currentBootSessionID: Fuzz.sameBootID
            )
        )
        if overlapOutcome.strategy != .none || overlapDeferred.pendingWindows != beforePending || overlapState != currentState {
            return "deferred restore did not fail closed on overlapping window ID"
        }
        return nil
    }

    private static func verifyDeferredRestore(
        deferred: inout DeferredSession,
        currentState: inout WMState,
        appearing: [SessionLiveWindow],
        context: DeferredFuzzContext
    ) -> (problem: String?, replays: Int) {
        var expectedFocusWindow: WindowID?
        if !context.editedMode,
           currentState.currentCoord == context.decoded.currentCoord,
           let beforeFocus = currentState.currentWorkspace.focusedWindow
        {
            let shifted = reduce(currentState, .command(.focus(.right))).state
            if let afterFocus = shifted.currentWorkspace.focusedWindow, afterFocus != beforeFocus {
                currentState = shifted
                expectedFocusWindow = afterFocus
            }
        }
        let outcome = deferred.restore(
            appearing: appearing,
            allLive: context.liveSameBoot.filter { entry in context.initialLive.contains { $0.id == entry.id } || appearing.contains { $0.id == entry.id } },
            into: &currentState,
            environment: DeferredSession.ReplayEnvironment(
                displays: context.state.primaryFirstDisplays,
                gaps: context.state.gaps,
                currentBootSessionID: Fuzz.sameBootID
            )
        )
        if !outcome.didRestore {
            return ("deferred restore did not restore appearing pending windows", 2)
        }
        if let violation = currentState.violations().first {
            return ("deferred restore violated \(violation.rule.rawValue): \(violation.detail)", 2)
        }
        if !context.editedMode {
            for entry in appearing where currentState.location(of: entry.id) == nil && !currentState.isFullScreen(entry.id) {
                return ("deferred restore lost window \(entry.id.rawValue)", 2)
            }
            if let expectedFocusWindow,
               currentState.currentCoord == context.decoded.currentCoord,
               currentState.location(of: expectedFocusWindow)?.display == currentState.focusedDisplay,
               Presentation(of: currentState).frames.contains(where: { $0.window == expectedFocusWindow }),
               currentState.currentWorkspace.focusedWindow != expectedFocusWindow
            {
                return ("deferred restore reverted visible focus from \(expectedFocusWindow.rawValue)", 2)
            }
        }
        return (nil, 2)
    }
}
