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
    /// Most recent snapshot from `session-save`, replayed by a subsequent `session-replay` line.
    private var savedSession: WMSessionSnapshot?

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
            let metadata = buildCaptureMetadata()
            let captured = WMSessionSnapshot.capture(
                from: state,
                windows: metadata,
                bootSessionID: bootSessionID
            )
            guard let encoded = captured.encode(), let decoded = WMSessionSnapshot.decode(from: encoded) else {
                throw SimulatorFailure(message: "session-save produced an invalid snapshot", status: EX_SOFTWARE)
            }
            savedSession = decoded
            let bootLabel = bootSessionID ?? "-"
            report += StateText.lines(state)
                + ["session saved boot=\(bootLabel) windows=\(decoded.windows.count)", "effects 0"]
        case let .sessionReplay(bootSessionID, liveWindows):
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
            let matchedIDs = result.matchedWindows.keys.sorted().map { String($0.rawValue) }
            let matchedText = matchedIDs.isEmpty ? "-" : matchedIDs.joined(separator: " ")
            let mode = result.isSameBoot ? "same-boot" : "cross-reboot"
            report += StateText.lines(state)
                + ["session replayed mode=\(mode) matched=\(matchedText)"]
                + ["effects \(effects.count)"]
                + effects.map { "  \(StateText.effect($0))" }
        }
        return report.joined(separator: "\n") + "\n"
    }

    /// Builds capture metadata from explicit annotations, falling back to deterministic positive PIDs.
    private func buildCaptureMetadata() -> [SessionWindowMetadata] {
        state.orderedWindows.map { id in
            let info = appMetadata[id] ?? AppInfo(processID: Int32(exactly: id.rawValue) ?? 1, bundleIdentifier: nil)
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
                input = given
            }
            let result = reduce(state, input)
            state = result.state
            collected.append(contentsOf: result.effects)
        }
        return collected
    }
}
