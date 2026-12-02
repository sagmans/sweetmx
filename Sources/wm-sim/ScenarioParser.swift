import Foundation
import WMCore

// The scenario file format. One line is one step: an input for the model, written the way a
// person would say it ("zoom in", "move left"). The file is input from outside the tool, so every
// word is checked, and the limits below keep a wrong or hostile file to minutes of work.

/// One thing a scenario line does to the model.
enum ScenarioStep: Equatable {
    /// A new window. The simulator numbers windows 1, 2, 3 in the order they open, so a scenario
    /// never has to invent window numbers and cannot open the same one twice by mistake.
    case create
    /// A new window placed directly onto `DisplayID` in `currentCoord`.
    case createOnDisplay(DisplayID)
    /// A new window placed directly onto `Coord` and optional `DisplayID` (proving per-app rules and multi-display placement).
    case createInWorkspace(Coord, display: DisplayID?)
    case input(Input)

    var opensWindow: Bool {
        switch self {
        case .create, .createOnDisplay, .createInWorkspace: true
        case .input: false
        }
    }
}

/// One line of a scenario file that does something.
struct ScenarioLine: Equatable {
    enum Action: Equatable {
        case steps([ScenarioStep])
        /// The same steps many times with one result block, for scenarios about long runs.
        case repeated([ScenarioStep], times: Int)
        case gaps(Gaps)
    }

    let text: String
    let action: Action
}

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
    }

    private static let commentPrefix = "#"
    private static let repeatKeyword = "repeat"
    private static let gapsKeyword = "gaps"
    private static let stepSeparator = ";"

    /// The words for what the platform layer reports. They are scenario words only: no user can
    /// say that a window opened.
    private static let events: [String: @Sendable (inout Words) throws(TextSyntaxError) -> ScenarioStep] = [
        "create": { _ in .create },
        "create-on": { words throws(TextSyntaxError) in
            let display = try parseDisplayID(&words)
            if words.rest.isEmpty {
                return .createOnDisplay(display)
            }
            return try .createInWorkspace(CommandText.parseWorkspaceTarget(&words), display: display)
        },
        "create-at": { words throws(TextSyntaxError) in try .createInWorkspace(CommandText.parseWorkspaceTarget(&words), display: nil) },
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

    private static let maxDisplaysPerLine = 8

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
        default:
            return try .steps([step(&words)])
        }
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

    private static func count(_ action: ScenarioLine.Action, isFirst: Bool, into totals: inout (steps: Int, windows: Int)) throws(TextSyntaxError) {
        let (steps, times): ([ScenarioStep], Int)
        switch action {
        case .gaps:
            // Scenario files set initial gaps once at the top so later lines exercise layout steps
            // against a fixed starting geometry; runtime reloads use `WindowEvent.gapsChanged`.
            guard isFirst else { throw TextSyntaxError(message: "gaps must be the first line that does something") }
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
