// The scenario file format. One line is one step: an input for the model, written the way a
// person would say it ("zoom in", "move left"). The file is input from outside the tool, so every
// word is checked, and the limits below keep a wrong or hostile file to minutes of work.

import Foundation
import WMCore

/// One thing a scenario line does to the model.
enum ScenarioStep: Equatable {
    /// A new window placed on optional `workspace` and `display`. The simulator numbers windows
    /// 1, 2, 3 in the order they open, so a scenario never invents window numbers or opens the
    /// same one twice by mistake.
    case create(workspace: Coord? = nil, display: DisplayID? = nil)
    /// A new window opened by an app with `(processID, bundleIdentifier)`, optional `display`, and
    /// optional `[[rules]]` workspace pin resolved via `WMState.placementWorkspace`.
    case createApp(processID: Int32, bundleIdentifier: String?, display: DisplayID? = nil, ruleWorkspace: Coord? = nil)
    /// Direct model event or command targeting existing windows or display geometry.
    case input(Input)

    /// True for steps that allocate a new window ID and count toward `ScenarioParser.Limit.windows`.
    var opensWindow: Bool {
        switch self {
        case .create, .createApp: true
        case .input: false
        }
    }
}

/// One line of a scenario file that does something.
struct ScenarioLine: Equatable {
    enum Action: Equatable {
        /// One event or command step executed with its full effect trace printed.
        case steps([ScenarioStep])
        /// The same steps many times with one result block, for scenarios about long runs.
        case repeated([ScenarioStep], times: Int)
        /// Initial inner/outer gaps, permitted only before any other executable line.
        case gaps(Gaps)
        /// Attaches non-PII `(processID, bundleIdentifier)` metadata to a window for session capture.
        case setApp(window: WindowID, processID: Int32, bundleIdentifier: String?)
        /// Captures `WMSessionSnapshot` and verifies JSON encode/decode round-trip.
        case sessionSave(bootSessionID: String?)
        /// Replays the most recently saved snapshot against live window descriptors.
        case sessionReplay(bootSessionID: String?, liveWindows: [SessionLiveWindow])
        /// Replays the saved snapshot while keeping unreachable same-boot windows deferred.
        case sessionReplayDeferred(bootSessionID: String?, liveWindows: [SessionLiveWindow], pending: [WindowID: Int32])
        /// Delivers newly reachable live windows (and optional full-screen exits) to `DeferredSession`.
        case sessionAppear(bootSessionID: String?, appearing: [SessionLiveWindow], exitedFullScreen: Set<WindowID>)
        /// Drops deferred entries absent from the listed alive `(windowID, processID)` pairs.
        case sessionPrune(alive: [WindowID: Int32])
        /// Persists the effective snapshot (merging surviving deferred windows) as the new `savedSession`.
        case sessionPersist(bootSessionID: String?)
    }

    /// Trimmed source line echoed verbatim (`> <text>`) in the deterministic output block.
    let text: String
    let action: Action
}

/// Strict parser enforcing scenario syntax and resource bounds before any line executes.
enum ScenarioParser {
    enum Limit {
        /// Scenario files are a few hundred bytes; this only stops a wrong path (a disk image, a
        /// log) from being read into memory.
        static let fileBytes = 1 << 20
        static let repeats = 100_000
        /// All steps of one file. The property run is the place for millions of inputs.
        static let totalSteps = 100_000
        /// The tree is walked by recursion and can be as deep as it has windows, so the window
        /// count bounds the stack. It also bounds the time of one step, and so, with the step
        /// limit, the time of a whole file.
        static let windows = 200
        /// Leaves room for subsequent `create` / `create-app` window IDs and safe `Int32` metadata
        /// fallback after a `session-replay` line without overflowing.
        static let maxLiveWindowID = UInt32(Int32.max) - UInt32(windows)
    }

    private static let commentPrefix = "#"
    private static let repeatKeyword = "repeat"
    private static let gapsKeyword = "gaps"
    private static let appKeyword = "app"
    private static let sessionSaveKeyword = "session-save"
    private static let sessionReplayKeyword = "session-replay"
    private static let sessionReplayDeferredKeyword = "session-replay-deferred"
    private static let sessionAppearKeyword = "session-appear"
    private static let sessionPruneKeyword = "session-prune"
    private static let sessionPersistKeyword = "session-persist"
    private static let pendingFlag = "--pending"
    private static let exitedFlag = "--exited"
    private static let noneToken = "-"
    private static let stepSeparator = ";"

    /// The words for what the platform layer reports. They are scenario words only: no user can
    /// say that a window opened.
    private static let events: [String: @Sendable (inout Words) throws(TextSyntaxError) -> ScenarioStep] = [
        "create": { _ in .create() },
        "create-on": { words throws(TextSyntaxError) in
            let display = try parseDisplayID(&words)
            let workspace: Coord? = words.rest.isEmpty ? nil : try CommandText.parseWorkspaceTarget(&words)
            return .create(workspace: workspace, display: display)
        },
        "create-at": { words throws(TextSyntaxError) in try .create(workspace: CommandText.parseWorkspaceTarget(&words), display: nil) },
        "create-app": { words throws(TextSyntaxError) in try parseCreateApp(&words) },
        "drag-display": { words throws(TextSyntaxError) in
            try .input(.event(.movedToDisplay(words.window(), parseDisplayID(&words))))
        },
        "destroy": { words throws(TextSyntaxError) in try .input(.event(.destroyed(words.window()))) },
        "focused": { words throws(TextSyntaxError) in try .input(.event(.focused(words.window()))) },
        "screen": { words throws(TextSyntaxError) in
            try .input(.event(.displayChanged(Rect(x: words.number(), y: words.number(), width: words.number(), height: words.number()))))
        },
        "displays": { words throws(TextSyntaxError) in
            try .input(.event(.displaysChanged(parseDisplays(&words))))
        },
        "fullscreen-enter": { words throws(TextSyntaxError) in try .input(.event(.enteredFullScreen(words.window()))) },
        "fullscreen-exit": { words throws(TextSyntaxError) in try .input(.event(.exitedFullScreen(words.window()))) },
        "min": { words throws(TextSyntaxError) in
            try .input(.event(.minimumSize(words.window(), Size(width: words.number(), height: words.number()))))
        },
    ]

    /// Bounds per-line multi-display declarations so malformed `displays` lines cannot bloat state.
    private static let maxDisplaysPerLine = 8

    /// Parses a positive 32-bit display identifier so zero or negative IDs fail fast.
    private static func parseDisplayID(_ words: inout Words) throws(TextSyntaxError) -> DisplayID {
        let rawID = try words.integer()
        guard rawID > 0, let id = UInt32(exactly: rawID) else {
            throw TextSyntaxError(message: "expected a positive display number, not '\(rawID)'")
        }
        return DisplayID(id)
    }

    private static func parseDisplays(_ words: inout Words) throws(TextSyntaxError) -> [DisplayScreen] {
        guard !words.rest.isEmpty else {
            throw TextSyntaxError(message: "expected at least one display (id x y width height)")
        }
        var screens: [DisplayScreen] = []
        while !words.rest.isEmpty {
            guard screens.count < maxDisplaysPerLine else {
                throw TextSyntaxError(message: "expected at most \(maxDisplaysPerLine) displays")
            }
            let displayID = try parseDisplayID(&words)
            let rect = try Rect(x: words.number(), y: words.number(), width: words.number(), height: words.number())
            screens.append(DisplayScreen(id: displayID, frame: rect))
        }
        return screens
    }

    /// The lines that do something, in order. Throws at the first bad line with its number, and
    /// checks the limits for the whole file before anything runs.
    static func parse(_ text: String) throws(TextSyntaxError) -> [ScenarioLine] {
        var lines: [ScenarioLine] = []
        var totals = (steps: 0, windows: 0)
        // Any line end and any blank between words: a file saved with Windows line ends or tabs
        // must mean the same as one saved on a Mac. `\r\n` is one character in Swift, so a split
        // on `\n` alone would read such a file as a single line.
        for (index, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(commentPrefix) else { continue }
            do {
                let action = try action(trimmed)
                try count(action, isFirst: lines.isEmpty, into: &totals)
                lines.append(ScenarioLine(text: trimmed, action: action))
            } catch {
                throw TextSyntaxError(message: "\(index + 1): \(error.message)")
            }
        }
        return lines
    }

    private static func action(_ line: String) throws(TextSyntaxError) -> ScenarioLine.Action {
        var words = Words(line)
        switch words.peek {
        case gapsKeyword:
            _ = try words.next("a keyword")
            let gaps = try Gaps(inner: words.number(), outer: words.number())
            try words.end()
            return .gaps(gaps)
        case repeatKeyword:
            _ = try words.next("a keyword")
            let times = try words.integer()
            guard (1 ... Limit.repeats).contains(times) else {
                throw TextSyntaxError(message: "a repeat count is from 1 to \(Limit.repeats)")
            }
            return try .repeated(stepList(words.rest), times: times)
        case appKeyword:
            _ = try words.next("a keyword")
            let window = try words.window()
            let pid = try parseProcessID(&words)
            let rawBundle = try words.next("a bundle identifier or '-'")
            try words.end()
            let bundle = try parseBundleIdentifier(String(rawBundle))
            return .setApp(window: window, processID: pid, bundleIdentifier: bundle)
        case sessionSaveKeyword:
            _ = try words.next("a keyword")
            let bootID = try parseOptionalBootID(&words)
            try words.end()
            return .sessionSave(bootSessionID: bootID)
        case sessionReplayKeyword:
            _ = try words.next("a keyword")
            let bootID = try parseOptionalBootID(&words)
            let live = try parseLiveWindows(&words)
            return .sessionReplay(bootSessionID: bootID, liveWindows: live)
        case sessionReplayDeferredKeyword, sessionAppearKeyword, sessionPruneKeyword, sessionPersistKeyword:
            return try parseDeferredAction(&words)
        default:
            return try .steps([step(&words)])
        }
    }

    private static func parseDeferredAction(_ words: inout Words) throws(TextSyntaxError) -> ScenarioLine.Action {
        let keyword = try words.next("a deferred session keyword")
        switch keyword {
        case sessionReplayDeferredKeyword:
            let bootID = try parseOptionalBootID(&words)
            let live = try parseLiveWindows(&words, stopBefore: pendingFlag)
            guard words.peek == pendingFlag else {
                throw TextSyntaxError(message: "expected '\(pendingFlag)' followed by <window>:<pid> entries")
            }
            _ = try words.next("'\(pendingFlag)'")
            let pending = try parseWindowPIDPairs(&words)
            guard !pending.isEmpty else {
                throw TextSyntaxError(message: "expected at least one <window>:<pid> entry after '\(pendingFlag)'")
            }
            return .sessionReplayDeferred(bootSessionID: bootID, liveWindows: live, pending: pending)
        case sessionAppearKeyword:
            let bootID = try parseOptionalBootID(&words)
            let appearing = try parseLiveWindows(&words, stopBefore: exitedFlag)
            let exited = try parseExitedWindowIDs(&words)
            return .sessionAppear(bootSessionID: bootID, appearing: appearing, exitedFullScreen: exited)
        case sessionPruneKeyword:
            return try .sessionPrune(alive: parseWindowPIDPairs(&words))
        case sessionPersistKeyword:
            let bootID = try parseOptionalBootID(&words)
            try words.end()
            return .sessionPersist(bootSessionID: bootID)
        default:
            throw TextSyntaxError(message: "unknown deferred session keyword '\(keyword)'")
        }
    }

    private static func parseExitedWindowIDs(_ words: inout Words) throws(TextSyntaxError) -> Set<WindowID> {
        guard words.peek == exitedFlag else { return [] }
        _ = try words.next("'\(exitedFlag)'")
        var exited: Set<WindowID> = []
        var seenCount = 0
        while !words.rest.isEmpty {
            guard seenCount < Limit.windows else {
                throw TextSyntaxError(message: "expected at most \(Limit.windows) exited full-screen window IDs")
            }
            seenCount += 1
            try exited.insert(words.window())
        }
        return exited
    }

    /// Parses a positive `Int32` PID so synthetic metadata matches valid macOS process identifiers.
    private static func parseProcessID(_ words: inout Words) throws(TextSyntaxError) -> Int32 {
        let raw = try words.integer()
        guard raw > 0, let pid = Int32(exactly: raw) else {
            throw TextSyntaxError(message: "expected a positive process id, not '\(raw)'")
        }
        return pid
    }

    /// Accepts `-` for bundleless apps; otherwise enforces the same bundle-ID rules as `SessionValidation`.
    private static func parseBundleIdentifier(_ raw: String) throws(TextSyntaxError) -> String? {
        if raw == noneToken {
            return nil
        }
        guard SessionValidation.isValidBundleIdentifier(raw) else {
            throw TextSyntaxError(message: "invalid bundle identifier '\(raw)'")
        }
        return raw
    }

    /// Accepts `-` for an absent boot ID; otherwise enforces `SessionValidation` formatting rules.
    private static func parseOptionalBootID(_ words: inout Words) throws(TextSyntaxError) -> String? {
        let raw = try String(words.next("a boot session id or '-'"))
        if raw == noneToken {
            return nil
        }
        guard SessionValidation.isValidBootSessionID(raw) else {
            throw TextSyntaxError(message: "invalid boot session id '\(raw)'")
        }
        return raw
    }

    /// Shared modifier tokens parsed across `create-app` and `session-replay` window specs.
    private enum WindowModifier {
        static let fullScreen = "fs"
        static let displayPrefix = "d="
        static let ruleWorkspacePrefix = "r="
    }

    /// Accumulates optional display and workspace-rule modifiers while rejecting duplicates.
    private struct PlacementModifiers {
        var display: DisplayID?
        var ruleWorkspace: Coord?
    }

    /// Applies a `d=<display>` or `r=<workspace>` modifier shared by `create-app` and
    /// `session-replay` tokens; returns `false` when `modifier` uses neither prefix.
    private static func applyPlacementModifier(
        _ modifier: String,
        into parsed: inout PlacementModifiers,
        context: String
    ) throws(TextSyntaxError) -> Bool {
        if modifier.hasPrefix(WindowModifier.displayPrefix) {
            let raw = modifier.dropFirst(WindowModifier.displayPrefix.count)
            guard let rawDisplay = UInt32(raw), rawDisplay > 0 else {
                throw TextSyntaxError(message: "invalid display modifier '\(modifier)'")
            }
            guard parsed.display == nil else {
                throw TextSyntaxError(message: "duplicate display modifier '\(modifier)'")
            }
            parsed.display = DisplayID(rawDisplay)
            return true
        }
        if modifier.hasPrefix(WindowModifier.ruleWorkspacePrefix) {
            let name = String(modifier.dropFirst(WindowModifier.ruleWorkspacePrefix.count))
            guard let coord = WorkspaceMap.defaults.coord(for: name) else {
                throw TextSyntaxError(message: "unknown workspace '\(name)' in '\(context)'")
            }
            guard parsed.ruleWorkspace == nil else {
                throw TextSyntaxError(message: "duplicate rule workspace modifier '\(modifier)'")
            }
            parsed.ruleWorkspace = coord
            return true
        }
        return false
    }

    /// Parses `create-app <pid> <bundle|-> [d=<display>] [r=<workspace>]`.
    private static func parseCreateApp(_ words: inout Words) throws(TextSyntaxError) -> ScenarioStep {
        let pid = try parseProcessID(&words)
        let rawBundle = try String(words.next("a bundle identifier or '-'"))
        let bundle = try parseBundleIdentifier(rawBundle)
        var modifiers = PlacementModifiers()
        while !words.rest.isEmpty {
            let token = try String(words.next("a create-app modifier"))
            guard try applyPlacementModifier(token, into: &modifiers, context: token) else {
                throw TextSyntaxError(message: "unknown create-app modifier '\(token)'")
            }
        }
        return .createApp(
            processID: pid,
            bundleIdentifier: bundle,
            display: modifiers.display,
            ruleWorkspace: modifiers.ruleWorkspace
        )
    }

    /// Parses `<wid>:<pid>:<bundle|->[,d=<display>][,r=<workspace>][,fs]` tokens in discovery order.
    private static func parseLiveWindows(_ words: inout Words, stopBefore: String? = nil) throws(TextSyntaxError) -> [SessionLiveWindow] {
        var result: [SessionLiveWindow] = []
        while !words.rest.isEmpty {
            if let stopBefore, words.peek == stopBefore {
                break
            }
            guard result.count < Limit.windows else {
                throw TextSyntaxError(message: "a session-replay lists at most \(Limit.windows) windows")
            }
            let token = try String(words.next("a live window spec"))
            let commaParts = token.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let coreParts = commaParts[0].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard coreParts.count == 3 else {
                throw TextSyntaxError(message: "invalid live window spec '\(token)'")
            }
            let (windowID, rawPID) = try parseWindowIDAndPID(
                rawWindow: coreParts[0],
                rawPID: coreParts[1],
                context: "live window spec '\(token)'"
            )
            let bundle = try parseBundleIdentifier(coreParts[2])
            var modifiers = PlacementModifiers()
            var isFullScreen = false

            for modifier in commaParts.dropFirst() {
                if modifier == WindowModifier.fullScreen {
                    isFullScreen = true
                } else if try !applyPlacementModifier(modifier, into: &modifiers, context: token) {
                    throw TextSyntaxError(message: "unknown live window modifier '\(modifier)'")
                }
            }

            result.append(SessionLiveWindow(
                id: windowID,
                processID: rawPID,
                bundleIdentifier: bundle,
                display: modifiers.display,
                ruleWorkspace: modifiers.ruleWorkspace,
                isFullScreen: isFullScreen
            ))
        }
        return result
    }

    /// Parses `<wid>:<pid>` pairs used by `session-replay-deferred` and `session-prune`.
    private static func parseWindowPIDPairs(_ words: inout Words) throws(TextSyntaxError) -> [WindowID: Int32] {
        var result: [WindowID: Int32] = [:]
        while !words.rest.isEmpty {
            guard result.count < Limit.windows else {
                throw TextSyntaxError(message: "expected at most \(Limit.windows) <window>:<pid> entries")
            }
            let token = try String(words.next("a <window>:<pid> pair"))
            let parts = token.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2 else {
                throw TextSyntaxError(message: "invalid <window>:<pid> pair '\(token)'")
            }
            let (id, rawPID) = try parseWindowIDAndPID(
                rawWindow: parts[0],
                rawPID: parts[1],
                context: "<window>:<pid> pair '\(token)'"
            )
            guard result[id] == nil else {
                throw TextSyntaxError(message: "duplicate window id '\(id.rawValue)' in <window>:<pid> list")
            }
            result[id] = rawPID
        }
        return result
    }

    /// Validates a `<wid>:<pid>` token pair against the simulator's positive ID and PID bounds.
    private static func parseWindowIDAndPID(
        rawWindow: String,
        rawPID: String,
        context: String
    ) throws(TextSyntaxError) -> (WindowID, Int32) {
        guard let wid = UInt32(rawWindow), wid > 0, wid <= Limit.maxLiveWindowID,
              let pid = Int32(rawPID), pid > 0
        else {
            throw TextSyntaxError(message: "invalid \(context)")
        }
        return (WindowID(wid), pid)
    }

    private static func stepList(_ words: ArraySlice<Substring>) throws(TextSyntaxError) -> [ScenarioStep] {
        var result: [ScenarioStep] = []
        for part in words.split(separator: Substring(stepSeparator), omittingEmptySubsequences: false) {
            var partWords = Words(part)
            try result.append(step(&partWords))
        }
        return result
    }

    private static func step(_ words: inout Words) throws(TextSyntaxError) -> ScenarioStep {
        guard let keyword = words.peek else {
            throw TextSyntaxError(message: "expected an input")
        }
        if let readEvent = events[keyword] {
            _ = try words.next("an input")
            let step = try readEvent(&words)
            try words.end()
            return step
        }
        if CommandText.recognizes(keyword) {
            return try .input(.command(CommandText.parse(&words, workspaces: .defaults)))
        }
        throw TextSyntaxError(message: "unknown input '\(keyword)'")
    }

    /// Enforces `gaps`-first ordering plus cumulative step and window-count limits before execution.
    private static func count(_ action: ScenarioLine.Action, isFirst: Bool, into totals: inout (steps: Int, windows: Int)) throws(TextSyntaxError) {
        let (steps, times): ([ScenarioStep], Int)
        switch action {
        case .gaps:
            // Scenario files set initial gaps once at the top so later lines exercise layout steps
            // against a fixed starting geometry; runtime reloads use `WindowEvent.gapsChanged`.
            guard isFirst else { throw TextSyntaxError(message: "gaps must be the first line that does something") }
            return
        case .setApp, .sessionSave, .sessionReplay, .sessionReplayDeferred, .sessionAppear, .sessionPrune, .sessionPersist:
            totals.steps += 1
            guard totals.steps <= Limit.totalSteps else {
                throw TextSyntaxError(message: "a scenario runs at most \(Limit.totalSteps) steps")
            }
            return
        case let .steps(list): (steps, times) = (list, 1)
        case let .repeated(list, count): (steps, times) = (list, count)
        }
        totals.steps += steps.count * times
        totals.windows += steps.count(where: \.opensWindow) * times
        guard totals.steps <= Limit.totalSteps else {
            throw TextSyntaxError(message: "a scenario runs at most \(Limit.totalSteps) steps")
        }
        guard totals.windows <= Limit.windows else {
            throw TextSyntaxError(message: "a scenario opens at most \(Limit.windows) windows")
        }
    }
}
