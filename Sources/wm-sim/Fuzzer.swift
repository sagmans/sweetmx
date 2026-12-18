// The property run: many random inputs, with the rules of a sound state checked after each one.
// Scenario files prove the cases someone thought of; this proves the rules hold in the states
// nobody thought of. It is seeded, so a failure gives a seed and a step that replay it exactly.

import Foundation
import WMCore

/// What the platform layer would hold after applying every effect so far. If the effects of each
/// step are complete, this always equals what the state says the screen must show.
private struct ScreenReplay {
    private var frames: [WindowID: Rect] = [:]
    private var hidden: Set<WindowID> = []
    private var focus: WindowID?

    /// Applies autonomous system events and emitted reducer effects to track the simulated screen.
    mutating func apply(_ input: Input, _ effects: [Effect]) {
        // What the system does by itself: a closed or full-screen window leaves the tiled desktop,
        // and a window it focused has the focus without any effect from the model.
        if case let .event(.destroyed(window)) = input {
            frames[window] = nil
            hidden.remove(window)
            focus = focus == window ? nil : focus
        }
        if case let .event(.enteredFullScreen(window)) = input {
            frames[window] = nil
            hidden.remove(window)
            focus = focus == window ? nil : focus
        }
        if case let .event(.focused(window)) = input, frames[window] != nil || hidden.contains(window) {
            focus = window
        }
        for effect in effects {
            switch effect {
            case let .setFrame(window, frame):
                frames[window] = frame
                hidden.remove(window)
            case let .hide(window):
                frames[window] = nil
                hidden.insert(window)
            case let .raiseAndFocus(window):
                focus = window
            }
        }
    }

    /// Nil when the replay matches, else what differs. An empty workspace has no focus to give,
    /// so the focus is compared only when the state names one.
    func difference(from wanted: Presentation) -> String? {
        if frames != Dictionary(wanted.frames.map { ($0.window, $0.frame) }, uniquingKeysWith: { first, _ in first }) {
            return "the effects left other frames than the state shows"
        }
        if hidden != Set(wanted.hidden) {
            return "the effects left other windows hidden than the state shows"
        }
        if let wantedFocus = wanted.focus, wantedFocus != focus {
            return "the effects left the focus on another window than the state shows"
        }
        return nil
    }
}

/// Seeded property runner exercising `WMState`, `reduce`, `StateCheck`, and periodic session round-trips.
struct Fuzzer {
    /// Upper limit for one run; the scenario check uses 100 000.
    private static let maximumSteps = 10_000_000
    /// Above this many windows a "created" turns into a "destroyed", so the run stays in the
    /// range of a real desktop and keeps removing as much as it adds.
    private static let windowCeiling = 24
    /// One input in this many uses a window the model does not hold, or opens one it holds.
    private static let strangerOdds = 10
    /// One coordinate in this many is at the end of `Int`, where a grid move must not overflow.
    private static let farCellOdds = 50
    /// Adjacent cells exercise normal grid navigation; `Int` extremes guard against overflow in moves.
    private static let nearCells = [-1, 0, 1]
    private static let farCells = [Int.max, Int.min]
    /// Offset that makes a window number the run never opens.
    private static let strangerOffset: UInt32 = 1_000_000

    private static let screens = [
        Rect(x: 0, y: 0, width: 1920, height: 1080),
        Rect(x: 0, y: 25, width: 1440, height: 875),
        Rect(x: -3840, y: 0, width: 3840, height: 1600),
        Rect(x: 0.5, y: 0.5, width: 800.5, height: 600.25),
        Rect(x: 0, y: 0, width: 1, height: 1),
        // Not usable; the model must keep the screen it has.
        Rect(x: 0, y: 0, width: 0, height: 0),
        Rect(x: 0, y: 0, width: -100, height: 100),
        Rect(x: .nan, y: 0, width: 100, height: 100),
        Rect(x: 0, y: 0, width: .infinity, height: 100),
        Rect(x: -1e308, y: 0, width: 1.5e308, height: 1080),
    ]
    /// A run is cut into one part for each of these, in order, and each part starts from an empty
    /// state. No gaps comes first: only there do the frames have to cover the whole screen. The
    /// rest are a usual config, an inner gap with no outer gap (the first box is then larger than
    /// the screen), a gap larger than the screen, and a number near the end of the range, which
    /// the model takes as its largest gap.
    private static let gapSettings = [
        Gaps.none,
        Gaps(inner: 10, outer: 10),
        Gaps(inner: 40, outer: 0),
        Gaps(inner: 5000, outer: 0),
        Gaps(inner: 1.7e308, outer: 5),
    ]
    /// Limits a real window can report, and readings that are no size at all. Some fit beside
    /// other windows, some are wider than every screen above, so both ways to divide a split run.
    private static let sizeLimits = [
        Size.smallestWindow,
        Size(width: 880, height: 300),
        Size(width: 300, height: 700),
        Size(width: 5000, height: 5000),
        Size(width: 0, height: 0),
        Size(width: -50, height: 200),
        Size(width: .nan, height: 400),
        Size(width: .infinity, height: 1e308),
    ]
    /// Mixes realistic steps, oversized deltas, zero, and non-finite values to verify safe clamping.
    private static let resizeAmounts: [Double] = [0.05, -0.05, 0.3, -0.3, 5, -5, 0, 1e308, .nan, .infinity, -.infinity]

    /// Pool larger than typical monitor setups so repeated unplug/replug cycles exercise
    /// evacuation and reconnect memory across many distinct display identifiers.
    private static let displayIDs = (UInt32(1) ... UInt32(20)).map(DisplayID.init)
    /// Within the `strangerOdds` branch, sends an empty display list half the time to verify fail-closed handling.
    private static let emptyDisplayListOdds = 2
    /// Injects degenerate frames into multi-display lists so invalid entries cannot corrupt layout.
    private static let irregularDisplayFrameOdds = 5
    /// Check full JSON session snapshot round-trip and replay every N fuzz steps.
    private static let sessionRoundTripInterval = 200
    /// Non-overlapping layouts covering primary, right, negative-x left, and vertically stacked monitors.
    private static let multiDisplayRects = [
        Rect(x: 0, y: 0, width: 1920, height: 1080),
        Rect(x: 1920, y: 0, width: 1440, height: 900),
        Rect(x: -1600, y: 0, width: 1600, height: 1000),
        Rect(x: 0, y: 1080, width: 2560, height: 1440),
    ]

    /// Weighted event categories ensuring creation outpaces destruction and churn exercises display/full-screen paths.
    private enum EventKind: CaseIterable {
        case created, movedToDisplay, destroyed, focused
        case displayChanged, displaysChanged, enteredFullScreen, exitedFullScreen, minimumSize, gapsChanged

        var weight: Int {
            switch self {
            case .created: 17
            case .destroyed: 8
            case .focused, .minimumSize: 5
            case .displaysChanged: 4
            case .movedToDisplay, .enteredFullScreen, .exitedFullScreen: 3
            case .displayChanged, .gapsChanged: 2
            }
        }
    }

    /// Weighted command categories prioritizing moves, focus, and zoom where layout bugs cluster.
    private enum CommandKind: CaseIterable {
        case focus, focusDisplay, move, moveToDisplay, split, resize, zoomIn, zoomOut
        case gridMove, gotoWorkspace, sendToWorkspace

        var weight: Int {
            switch self {
            case .move: 11
            case .focus: 9
            case .zoomIn: 8
            case .zoomOut: 7
            case .split, .resize, .gridMove: 6
            case .sendToWorkspace, .focusDisplay, .moveToDisplay: 4
            case .gotoWorkspace: 3
            }
        }
    }

    /// Each kind of input and how often it comes up. Windows open more often than they close, so
    /// trees grow deep enough for zoom and move to matter.
    private enum Kind {
        case event(EventKind)
        case command(CommandKind)

        static let deck: [Kind] =
            EventKind.allCases.flatMap { Array(repeating: .event($0), count: $0.weight) }
                + CommandKind.allCases.flatMap { Array(repeating: .command($0), count: $0.weight) }
    }

    /// Maximum number of candidate windows sampled per step when testing `placementWorkspace`.
    private static let placementSampleMax = 4

    private var random: SeededGenerator
    private var state = WMState(screen: Fuzzer.screens[0])
    private var replay = ScreenReplay()
    /// Tracks active tiled and native full-screen IDs separately so events target valid, duplicate, or closed windows.
    private var live: [WindowID] = []
    private var fullScreen: [WindowID] = []
    private var opened: UInt32 = 0
    private var peak = (windows: 0, workspaces: 0)
    private var effectCount = 0

    /// Parses a bounded step count within `1 ... maximumSteps`; nil otherwise so bad arguments fail closed.
    static func stepCount(_ text: String) -> Int? {
        Int(text).flatMap { (1 ... maximumSteps).contains($0) ? $0 : nil }
    }

    /// Confirms `StateRule.undetected()` is empty, then runs `steps` across `gapSettings` with periodic session round-trips.
    static func run(steps: Int, seed: UInt64) throws(SimulatorFailure) -> String {
        // A checker that cannot see a broken state would pass every run, so it is tested first.
        let blind = StateRule.undetected()
        guard blind.isEmpty else {
            throw SimulatorFailure(message: "the state check does not see: \(blind.map(\.rawValue).joined(separator: ", "))", status: EX_SOFTWARE)
        }
        var fuzzer = Fuzzer(random: SeededGenerator(seed: seed))
        var part = -1
        for step in 1 ... steps {
            let wanted = (step - 1) * gapSettings.count / steps
            if wanted != part {
                part = wanted
                fuzzer.restart(gaps: gapSettings[part])
            }
            let input = fuzzer.nextInput()
            if let problem = fuzzer.apply(input) {
                // The step count is part of the replay: it decides where each gap setting starts.
                let place = "step \(step) of \(steps), seed \(seed), gaps \(fuzzer.state.gaps.inner) \(fuzzer.state.gaps.outer)"
                throw SimulatorFailure(message: "fuzz failed at \(place): \(problem); input \(input)", status: EX_SOFTWARE)
            }
            if step % sessionRoundTripInterval == 0,
               let problem = SessionRoundTrip.verifyRoundTrip(state: fuzzer.state, generator: &fuzzer.random).problem
            {
                let place = "step \(step) of \(steps), seed \(seed), gaps \(fuzzer.state.gaps.inner) \(fuzzer.state.gaps.outer)"
                throw SimulatorFailure(message: "fuzz session round-trip failed at \(place): \(problem)", status: EX_SOFTWARE)
            }
        }
        return "fuzz ok: steps=\(steps) seed=\(seed) rules=\(StateRule.allCases.count) gap-settings=\(min(steps, gapSettings.count)) "
            + "peak-windows=\(fuzzer.peak.windows) peak-workspaces=\(fuzzer.peak.workspaces) effects=\(fuzzer.effectCount)\n"
    }

    /// Starts again from an empty state, as the app does at launch with a new config. The window
    /// numbers go on, so a window of an earlier part is a stranger in the next.
    private mutating func restart(gaps: Gaps) {
        state = WMState(screen: Fuzzer.screens[0], gaps: gaps)
        replay = ScreenReplay()
        live = []
        fullScreen = []
    }

    /// Applies one input and returns what went wrong, or nil.
    private mutating func apply(_ input: Input) -> String? {
        let (next, effects) = reduce(state, input)
        replay.apply(input, effects)
        state = next
        effectCount += effects.count
        peak = (max(peak.windows, live.count), max(peak.workspaces, state.grid.cells.count))
        let presentation = Presentation(of: state)
        if let violation = state.violations(presentation: presentation).first {
            return "\(violation.rule.rawValue): \(violation.detail)"
        }
        if let problem = replay.difference(from: presentation) {
            return problem
        }
        return verifyPlacementWorkspace()
    }

    /// Verifies workspace-first rule placement invariants on `WMState.placementWorkspace` against
    /// a deterministic independent oracle built from `state.activeWorkspaceWindows`.
    private mutating func verifyPlacementWorkspace() -> String? {
        let current = state.currentCoord
        let ruleWorkspace = state.alternateRuleWorkspace
        let activeList = state.activeWorkspaceWindows
        let activeSet = Set(activeList)

        var subset: Set<WindowID> = []
        let pool = live + fullScreen + [stranger]
        let sampleCount = random.index(below: Self.placementSampleMax)
        for _ in 0 ..< sampleCount where !pool.isEmpty {
            subset.insert(pool[random.index(below: pool.count)])
        }

        if state.placementWorkspace(ruleWorkspace: nil, isSameAppWindow: subset.contains) != current {
            return "placementWorkspace moved an unpinned window away from currentCoord"
        }
        if state.placementWorkspace(ruleWorkspace: current, isSameAppWindow: subset.contains) != current {
            return "placementWorkspace moved a current-workspace pin away from currentCoord"
        }
        if state.placementWorkspace(ruleWorkspace: ruleWorkspace, isSameAppWindow: { _ in false }) != ruleWorkspace {
            return "placementWorkspace ignored ruleWorkspace when no sibling matched"
        }
        let expectedSubset = subset.isDisjoint(with: activeSet) ? ruleWorkspace : current
        if state.placementWorkspace(ruleWorkspace: ruleWorkspace, isSameAppWindow: subset.contains) != expectedSubset {
            return "placementWorkspace disagreed with active-workspace presence oracle"
        }
        if let activeSample = activeList.first,
           state.placementWorkspace(ruleWorkspace: ruleWorkspace, isSameAppWindow: { $0 == activeSample }) != current
        {
            return "placementWorkspace failed to keep window on active workspace holding a sibling"
        }
        if let inactiveSample = live.first(where: { !activeSet.contains($0) }),
           state.placementWorkspace(ruleWorkspace: ruleWorkspace, isSameAppWindow: { $0 == inactiveSample }) != ruleWorkspace
        {
            return "placementWorkspace wrongly matched a sibling on an inactive workspace"
        }
        return nil
    }

    private mutating func nextInput() -> Input {
        switch pick(Kind.deck, or: .event(.created)) {
        case let .event(kind): .event(nextEvent(kind))
        case let .command(kind): .command(nextCommand(kind))
        }
    }

    private mutating func nextEvent(_ kind: EventKind) -> WindowEvent {
        switch kind {
        case .created where live.count < Fuzzer.windowCeiling: nextCreatedEvent()
        case .created, .destroyed: .destroyed(closeWindow())
        case .movedToDisplay: .movedToDisplay(someWindow(), someDisplayID())
        case .focused: .focused(someWindow())
        case .displayChanged: .displayChanged(pick(Fuzzer.screens, or: Fuzzer.screens[0]))
        case .displaysChanged: .displaysChanged(nextDisplays())
        case .enteredFullScreen: .enteredFullScreen(enterFullScreenWindow())
        case .exitedFullScreen: .exitedFullScreen(exitFullScreenWindow())
        case .minimumSize: .minimumSize(someWindow(), pick(Fuzzer.sizeLimits, or: .smallestWindow))
        case .gapsChanged: .gapsChanged(pick(Fuzzer.gapSettings, or: .none))
        }
    }

    private mutating func nextCreatedEvent() -> WindowEvent {
        let workspace: Coord? = oneIn(5) ? cell() : nil
        let display: DisplayID? = oneIn(2) ? someDisplayID() : nil
        return .created(openWindow(), workspace: workspace, display: display)
    }

    private mutating func someDisplayID() -> DisplayID {
        let connected = state.orderedDisplays.map(\.id)
        if !connected.isEmpty, !oneIn(Fuzzer.strangerOdds) {
            return pick(connected, or: .main)
        }
        return pick(Fuzzer.displayIDs, or: .main)
    }

    private mutating func nextDisplays() -> [DisplayScreen] {
        // Occasionally send empty or invalid display lists so the model proves it fails closed.
        if oneIn(Fuzzer.strangerOdds) {
            return oneIn(Fuzzer.emptyDisplayListOdds)
                ? []
                : [DisplayScreen(id: pick(Fuzzer.displayIDs, or: .main), frame: pick(Fuzzer.screens, or: Fuzzer.screens[0]))]
        }
        let count = 1 + random.index(below: Fuzzer.multiDisplayRects.count)
        var chosen: [DisplayScreen] = []
        chosen.reserveCapacity(count)
        for slot in 0 ..< count {
            let id = pick(Fuzzer.displayIDs, or: .main)
            let frame = oneIn(Fuzzer.irregularDisplayFrameOdds)
                ? pick(Fuzzer.screens, or: Fuzzer.screens[0])
                : Fuzzer.multiDisplayRects[slot]
            chosen.append(DisplayScreen(id: id, frame: frame))
        }
        return chosen
    }

    private mutating func enterFullScreenWindow() -> WindowID {
        let window = someWindow()
        if live.contains(window), !fullScreen.contains(window) {
            fullScreen.append(window)
        }
        return window
    }

    /// Occasionally picks a non-full-screen or unknown ID to prove exit handling stays idempotent.
    private mutating func exitFullScreenWindow() -> WindowID {
        if !fullScreen.isEmpty, !oneIn(Fuzzer.strangerOdds) {
            let index = random.index(below: fullScreen.count)
            return fullScreen.remove(at: index)
        }
        return someWindow()
    }

    private mutating func nextCommand(_ kind: CommandKind) -> Command {
        switch kind {
        case .focus: .focus(direction())
        case .focusDisplay: .focusDisplay(pick(DisplayTarget.allCases, or: .next))
        case .move: .move(direction())
        case .moveToDisplay: .moveToDisplay(pick(DisplayTarget.allCases, or: .next))
        case .split: .split(pick(Axis.allCases, or: .horizontal))
        case .resize: .resize(direction(), amount: pick(Fuzzer.resizeAmounts, or: 0))
        case .zoomIn: .zoomIn
        case .zoomOut: .zoomOut
        case .gridMove: .gridMove(direction())
        case .gotoWorkspace: .gotoWorkspace(cell())
        case .sendToWorkspace: .sendToWorkspace(cell())
        }
    }

    private mutating func pick<Value>(_ values: [Value], or fallback: Value) -> Value {
        values.isEmpty ? fallback : values[random.index(below: values.count)]
    }

    private mutating func direction() -> Direction {
        pick(Direction.allCases, or: .left)
    }

    private mutating func oneIn(_ odds: Int) -> Bool {
        random.index(below: odds) == 0
    }

    private mutating func cell() -> Coord {
        func coordinate() -> Int {
            oneIn(Fuzzer.farCellOdds) ? pick(Fuzzer.farCells, or: 0) : pick(Fuzzer.nearCells, or: 0)
        }
        return Coord(x: coordinate(), y: coordinate())
    }

    /// Window identifier strictly ahead of `opened` so the model always treats it as unknown.
    private var stranger: WindowID {
        WindowID(opened + Fuzzer.strangerOffset)
    }

    private mutating func someWindow() -> WindowID {
        oneIn(Fuzzer.strangerOdds) ? stranger : pick(live, or: stranger)
    }

    /// A new window, or now and then one that is already open: the platform layer can report a
    /// window twice, and the model must hold it once.
    private mutating func openWindow() -> WindowID {
        if oneIn(Fuzzer.strangerOdds), !live.isEmpty {
            return pick(live, or: stranger)
        }
        opened += 1
        live.append(WindowID(opened))
        return WindowID(opened)
    }

    private mutating func closeWindow() -> WindowID {
        let window = someWindow()
        live.removeAll { $0 == window }
        fullScreen.removeAll { $0 == window }
        return window
    }
}
