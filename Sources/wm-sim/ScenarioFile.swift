// Runs one scenario file through the model and prints, after each line, what a user would see:
// where they are, the tree, the frame of each visible window, the hidden windows, and the effects
// the line caused. The output is compared with a committed expected file, byte for byte, so it
// uses whole numbers and one fixed order.

import Foundation
import WMCore

/// Executes a parsed scenario file and emits deterministic blocks compared byte-for-byte against `.expected` files.
enum ScenarioFile {
    /// The display a scenario starts on, unless its first lines say otherwise. A common size, so
    /// the expected frames are easy to check by hand.
    private static let defaultScreen = Rect(x: 0, y: 0, width: 1920, height: 1080)

    static func run(path: String) throws(SimulatorFailure) -> String {
        let text = try readUTF8(path: path, limit: ScenarioParser.Limit.fileBytes)
        let lines: [ScenarioLine]
        do {
            lines = try ScenarioParser.parse(text)
        } catch {
            throw SimulatorFailure(message: "\(path):\(error.message)", status: EX_DATAERR)
        }
        var simulation = Simulation(state: WMState(screen: defaultScreen))
        // One empty line between blocks and none after the last: the result is committed as an
        // expected file, and the commit check refuses a file that ends in an empty line.
        var blocks: [String] = []
        blocks.reserveCapacity(lines.count)
        for line in lines {
            try blocks.append(simulation.run(line))
        }
        return blocks.joined(separator: "\n")
    }
}

/// The model plus the one thing a scenario needs that the model does not hold: the number of the
/// next window to open, plus optional simulated app metadata and saved session snapshot.
struct Simulation {
    /// Non-PII app identity assigned via `app` or `create-app` for session capture and sibling affinity checks.
    private struct AppInfo {
        let processID: Int32
        let bundleIdentifier: String?

        var identity: AppIdentity {
            AppIdentity(bundleIdentifier: bundleIdentifier, processID: processID)
        }
    }

    private(set) var state: WMState
    private var windowsOpened: UInt32 = 0
    private var appMetadata: [WindowID: AppInfo] = [:]
    /// Most recent snapshot from `session-save` or `session-persist`, replayed by subsequent lines.
    private var savedSession: WMSessionSnapshot?
    /// Active deferred startup session awaiting unreachable same-boot windows.
    private var deferredSession: DeferredSession?

    init(state: WMState) {
        self.state = state
    }

    /// Runs one line and returns its result block.
    mutating func run(_ line: ScenarioLine) throws(SimulatorFailure) -> String {
        var report = ["> \(line.text)"]
        switch line.action {
        case let .gaps(gaps):
            // The parser accepts gaps only before any other line, so this is still the start.
            state = WMState(screen: state.screen, gaps: gaps)
            report += StateText.lines(state) + ["effects 0"]
        case let .steps(steps):
            let effects = try apply(steps)
            report += StateText.lines(state) + ["effects \(effects.count)"] + effects.map { "  \(StateText.effect($0))" }
        case let .repeated(steps, times):
            // The count only: a long run would print thousands of effect lines that no reader
            // checks. The state after the run is what the scenario is about.
            var count = 0
            for _ in 0 ..< times {
                count += try apply(steps).count
            }
            report += StateText.lines(state) + ["effects \(count)"]
        case let .setApp(window, processID, bundleIdentifier):
            appMetadata[window] = AppInfo(processID: processID, bundleIdentifier: bundleIdentifier)
            report += StateText.lines(state) + ["effects 0"]
        case let .sessionSave(bootSessionID):
            report += try runSessionSave(bootSessionID: bootSessionID)
        case let .sessionReplay(bootSessionID, liveWindows):
            report += try runSessionReplay(bootSessionID: bootSessionID, liveWindows: liveWindows, pending: nil)
        case let .sessionReplayDeferred(bootSessionID, liveWindows, pending):
            report += try runSessionReplay(bootSessionID: bootSessionID, liveWindows: liveWindows, pending: pending)
        case let .sessionAppear(bootSessionID, appearing, exitedFullScreen):
            report += try runSessionAppear(bootSessionID: bootSessionID, appearing: appearing, exitedFullScreen: exitedFullScreen)
        case let .sessionPrune(alive):
            report += try runSessionPrune(alive: alive)
        case let .sessionPersist(bootSessionID):
            report += try runSessionPersist(bootSessionID: bootSessionID)
        }
        return report.joined(separator: "\n") + "\n"
    }

    private mutating func runSessionSave(bootSessionID: String?) throws(SimulatorFailure) -> [String] {
        let captured = WMSessionSnapshot.capture(
            from: state,
            windows: buildCaptureMetadata(),
            bootSessionID: bootSessionID
        )
        let decoded = try roundTrip(captured, operation: "session-save")
        savedSession = decoded
        let bootLabel = bootSessionID ?? "-"
        return StateText.lines(state)
            + ["session saved boot=\(bootLabel) windows=\(decoded.windows.count)", "effects 0"]
    }

    private mutating func runSessionPrune(alive: [WindowID: Int32]) throws(SimulatorFailure) -> [String] {
        guard var deferred = deferredSession else {
            throw SimulatorFailure(message: "session-prune requires an active deferred session", status: EX_DATAERR)
        }
        let pruneOutcome = deferred.pruneClosed { id, pid in alive[id] == pid }
        deferredSession = pruneOutcome == .emptied ? nil : deferred
        let remaining = formatWindowIDs(deferred.pendingWindows.keys)
        return StateText.lines(state) + ["session pruned remaining=\(remaining)", "effects 0"]
    }

    private mutating func runSessionPersist(bootSessionID: String?) throws(SimulatorFailure) -> [String] {
        let metadata = buildCaptureMetadata()
        let captured: WMSessionSnapshot
        if let deferredSession {
            guard let persisted = deferredSession.mergedSnapshotForPersistence(
                liveState: state,
                liveMetadata: metadata,
                liveDisplays: state.primaryFirstDisplays,
                bootSessionID: bootSessionID
            ) else {
                throw SimulatorFailure(message: "session-persist failed closed on deferred merge", status: EX_SOFTWARE)
            }
            captured = persisted
        } else {
            captured = WMSessionSnapshot.capture(from: state, windows: metadata, bootSessionID: bootSessionID)
        }
        let decoded = try roundTrip(captured, operation: "session-persist")
        savedSession = decoded
        let bootLabel = bootSessionID ?? "-"
        let deferredCount = deferredSession?.pendingWindows.count ?? 0
        return StateText.lines(state)
            + ["session persisted boot=\(bootLabel) windows=\(decoded.windows.count) deferred=\(deferredCount)", "effects 0"]
    }

    private mutating func runSessionReplay(
        bootSessionID: String?,
        liveWindows: [SessionLiveWindow],
        pending: [WindowID: Int32]?
    ) throws(SimulatorFailure) -> [String] {
        guard let savedSession else {
            throw SimulatorFailure(message: "session-replay requires an earlier session-save", status: EX_DATAERR)
        }
        guard let result = WMState.replaying(
            savedSession,
            displays: state.primaryFirstDisplays,
            gaps: state.gaps,
            currentBootSessionID: bootSessionID,
            liveWindows: liveWindows
        ) else {
            throw SimulatorFailure(message: "session-replay failed closed on valid scenario", status: EX_SOFTWARE)
        }
        if let violation = result.state.violations().first {
            throw SimulatorFailure(
                message: "session-replay violated \(violation.rule.rawValue): \(violation.detail)",
                status: EX_SOFTWARE
            )
        }
        // Diff against an empty state with the same displays and gaps so the block lists every initial placement effect.
        let empty = WMState(displays: state.primaryFirstDisplays, gaps: state.gaps) ?? WMState(screen: state.screen, gaps: state.gaps)
        let effects = Presentation(of: empty).effects(to: Presentation(of: result.state))
        state = result.state
        // Advance past replayed IDs so subsequent `create` steps cannot collide with a live window.
        windowsOpened = max(windowsOpened, liveWindows.map(\.id.rawValue).max() ?? 0)
        appMetadata = Dictionary(
            liveWindows.map { ($0.id, AppInfo(processID: $0.processID, bundleIdentifier: $0.bundleIdentifier)) },
            uniquingKeysWith: { first, _ in first }
        )
        if let pending {
            deferredSession = DeferredSession(snapshot: savedSession, isSameBoot: result.isSameBoot, pendingWindows: pending)
            if let deferredSession {
                windowsOpened = max(windowsOpened, deferredSession.pendingWindows.keys.map(\.rawValue).max() ?? 0)
            }
        } else {
            deferredSession = nil
        }
        let matchedText = formatWindowIDs(result.matchedWindows.keys)
        let mode = result.isSameBoot ? "same-boot" : "cross-reboot"
        var lines = StateText.lines(state)
        if pending != nil {
            let deferredText = formatWindowIDs(deferredSession?.pendingWindows.keys)
            lines.append("session replayed mode=\(mode) matched=\(matchedText) deferred=\(deferredText)")
        } else {
            lines.append("session replayed mode=\(mode) matched=\(matchedText)")
        }
        return lines + ["effects \(effects.count)"] + effects.map { "  \(StateText.effect($0))" }
    }

    private mutating func runSessionAppear(
        bootSessionID: String?,
        appearing: [SessionLiveWindow],
        exitedFullScreen: Set<WindowID>
    ) throws(SimulatorFailure) -> [String] {
        guard var deferred = deferredSession else {
            throw SimulatorFailure(message: "session-appear requires an active deferred session", status: EX_DATAERR)
        }
        let previousState = state
        var seen: Set<WindowID> = []
        var allLive: [SessionLiveWindow] = []
        for id in state.orderedWindows where seen.insert(id).inserted {
            let info = metadata(for: id)
            let isFS = exitedFullScreen.contains(id) ? false : state.isFullScreen(id)
            allLive.append(SessionLiveWindow(
                id: id,
                processID: info.processID,
                bundleIdentifier: info.bundleIdentifier,
                display: state.displayID(of: id) ?? state.fullScreenDisplay(of: id),
                ruleWorkspace: nil,
                isFullScreen: isFS
            ))
        }
        for entry in appearing where seen.insert(entry.id).inserted {
            allLive.append(entry)
        }
        var nextState = state
        let outcome = deferred.restore(
            appearing: appearing,
            allLive: allLive,
            into: &nextState,
            environment: DeferredSession.ReplayEnvironment(
                displays: state.primaryFirstDisplays,
                gaps: state.gaps,
                currentBootSessionID: bootSessionID
            ),
            exitedFullScreen: exitedFullScreen
        )
        if outcome.strategy == .merged {
            for entry in appearing where outcome.matchedRecords[entry.id] != nil {
                appMetadata[entry.id] = AppInfo(processID: entry.processID, bundleIdentifier: entry.bundleIdentifier)
            }
            let placementState = nextState
            for entry in outcome.unmatchedAppearing {
                let targetWorkspace = placementState.placementWorkspace(ruleWorkspace: entry.ruleWorkspace) { candidateID in
                    let candidate = appMetadata[candidateID]
                    return candidate?.identity == AppIdentity(bundleIdentifier: entry.bundleIdentifier, processID: entry.processID)
                }
                appMetadata[entry.id] = AppInfo(processID: entry.processID, bundleIdentifier: entry.bundleIdentifier)
                nextState = reduce(nextState, .event(.created(entry.id, workspace: targetWorkspace, display: entry.display))).state
                if entry.isFullScreen {
                    nextState = reduce(nextState, .event(.enteredFullScreen(entry.id))).state
                }
            }
        }
        if let violation = nextState.violations().first {
            throw SimulatorFailure(
                message: "session-appear violated \(violation.rule.rawValue): \(violation.detail)",
                status: EX_SOFTWARE
            )
        }
        let effects = Presentation(of: previousState).effects(to: Presentation(of: nextState))
        state = nextState
        if outcome.didRestore {
            windowsOpened = max(windowsOpened, appearing.map(\.id.rawValue).max() ?? 0)
            for entry in appearing {
                appMetadata[entry.id] = AppInfo(processID: entry.processID, bundleIdentifier: entry.bundleIdentifier)
            }
            deferredSession = outcome.isComplete ? nil : deferred
        }
        let restoredText = formatWindowIDs(outcome.matchedRecords.keys)
        let remainingText = formatWindowIDs(deferredSession?.pendingWindows.keys)
        return StateText.lines(state)
            + ["session appeared restored=\(restoredText) remaining=\(remainingText)"]
            + ["effects \(effects.count)"]
            + effects.map { "  \(StateText.effect($0))" }
    }

    private func roundTrip(_ snapshot: WMSessionSnapshot, operation: String) throws(SimulatorFailure) -> WMSessionSnapshot {
        guard let encoded = snapshot.encode(), let decoded = WMSessionSnapshot.decode(from: encoded) else {
            throw SimulatorFailure(message: "\(operation) produced an invalid snapshot", status: EX_SOFTWARE)
        }
        return decoded
    }

    private func formatWindowIDs(_ ids: (some Sequence<WindowID>)?) -> String {
        guard let ids else { return "-" }
        let sorted = ids.sorted().map { String($0.rawValue) }
        return sorted.isEmpty ? "-" : sorted.joined(separator: " ")
    }

    private enum Default {
        /// Deterministic fallback PID for synthetic windows created without explicit `app` metadata.
        static let fallbackProcessID: Int32 = 1
    }

    private func metadata(for id: WindowID) -> AppInfo {
        appMetadata[id] ?? AppInfo(processID: Int32(exactly: id.rawValue) ?? Default.fallbackProcessID, bundleIdentifier: nil)
    }

    /// Builds capture metadata from explicit annotations, falling back to deterministic positive PIDs.
    private func buildCaptureMetadata() -> [SessionWindowMetadata] {
        state.orderedWindows.map { id in
            let info = metadata(for: id)
            return SessionWindowMetadata(
                windowID: id,
                processID: info.processID,
                bundleIdentifier: info.bundleIdentifier,
                originalFrame: nil
            )
        }
    }

    /// Allocates strictly increasing window IDs while rejecting `UInt32` wraparound.
    private mutating func nextWindowID() throws(SimulatorFailure) -> WindowID {
        let (next, overflow) = windowsOpened.addingReportingOverflow(1)
        guard !overflow else {
            throw SimulatorFailure(message: "window identifier counter overflowed", status: EX_DATAERR)
        }
        windowsOpened = next
        return WindowID(next)
    }

    /// Translates scenario steps into reducer inputs, resolving `create-app` affinity against existing
    /// simulated windows and pruning metadata on destroy.
    private mutating func apply(_ steps: [ScenarioStep]) throws(SimulatorFailure) -> [Effect] {
        var collected: [Effect] = []
        for step in steps {
            let input: Input
            switch step {
            case let .create(workspace, display):
                let windowID = try nextWindowID()
                input = .event(.created(windowID, workspace: workspace, display: display))
            case let .createApp(processID, bundleIdentifier, display, ruleWorkspace):
                let windowID = try nextWindowID()
                let target = AppInfo(processID: processID, bundleIdentifier: bundleIdentifier)
                let targetWorkspace = state.placementWorkspace(ruleWorkspace: ruleWorkspace) { candidateID in
                    candidateID != windowID && appMetadata[candidateID]?.identity == target.identity
                }
                appMetadata[windowID] = target
                input = .event(.created(windowID, workspace: targetWorkspace, display: display))
            case let .input(given):
                if case let .event(.destroyed(destroyedID)) = given {
                    appMetadata.removeValue(forKey: destroyedID)
                }
                if case let .command(command) = given, command.mutatesLayout {
                    deferredSession?.markUserEdited()
                }
                if case .event(.movedToDisplay) = given {
                    deferredSession?.markUserEdited()
                }
                input = given
            }
            let result = reduce(state, input)
            state = result.state
            collected.append(contentsOf: result.effects)
        }
        return collected
    }
}
