// The words of the window manager, as text. A command is written the way a person would say it
// ("zoom in", "move left"). Scenario files, the control tool, and the config file all read and
// format commands through this file so the vocabulary lives in one place and can never drift.
//
// Text comes from outside the model, so every word is checked and a bad one is named in the error.

import Foundation

/// Table-driven parser and canonical formatter for window manager commands shared by scenarios,
/// config bindings, and the debug control socket so one grammar governs every caller.
public enum CommandText {
    /// Keeps formatted floats compact (for example `0.1` instead of `0.100000`) in summaries.
    static let numberFormat = "%.6g"

    public static let directions: [String: Direction] = ["left": .left, "right": .right, "up": .up, "down": .down]
    private static let displayKeyword = "display"
    private static let displayTargets: [String: DisplayTarget] = [
        "left": .direction(.left),
        "right": .direction(.right),
        "up": .direction(.up),
        "down": .direction(.down),
        "next": .next,
        "prev": .prev,
    ]
    private static let axes: [String: Axis] = ["horizontal": .horizontal, "vertical": .vertical]
    private static let zooms: [String: Command] = ["in": .zoomIn, "out": .zoomOut]

    /// Every command word and how its arguments are read. A table, so the format is in one place
    /// and a new command is one row.
    private static let readers: [String: @Sendable (inout Words, WorkspaceMap) throws(TextSyntaxError) -> Command] = [
        "focus": { words, _ throws(TextSyntaxError) in
            try parseDirectionOrDisplay(&words, window: Command.focus, display: Command.focusDisplay)
        },
        "move": { words, _ throws(TextSyntaxError) in
            try parseDirectionOrDisplay(&words, window: Command.move, display: Command.moveToDisplay)
        },
        "split": { words, _ throws(TextSyntaxError) in try .split(words.oneOf(axes, "an axis")) },
        "resize": { words, _ throws(TextSyntaxError) in try .resize(words.oneOf(directions, "a direction"), amount: words.number()) },
        "zoom": { words, _ throws(TextSyntaxError) in try words.oneOf(zooms, "in or out") },
        "grid": { words, _ throws(TextSyntaxError) in try .gridMove(words.oneOf(directions, "a direction")) },
        "goto": { words, workspaces throws(TextSyntaxError) in try .gotoWorkspace(parseWorkspaceTarget(&words, workspaces: workspaces)) },
        "send": { words, workspaces throws(TextSyntaxError) in try .sendToWorkspace(parseWorkspaceTarget(&words, workspaces: workspaces)) },
    ]

    /// True when `keyword` names a window manager command recognized by `parse(_:workspaces:)`.
    public static func recognizes(_ keyword: String) -> Bool {
        readers[keyword] != nil
    }

    /// Reads one whole command, such as `resize left 0.1`, `goto W`, or `send 1 0`.
    public static func command(_ text: String, workspaces: WorkspaceMap = .defaults) throws(TextSyntaxError) -> Command {
        var words = Words(text)
        return try parse(&words, workspaces: workspaces)
    }

    /// Reads one whole command from an already-tokenized `Words` stream.
    public static func parse(_ words: inout Words, workspaces: WorkspaceMap = .defaults) throws(TextSyntaxError) -> Command {
        let keyword = try String(words.next("a command"))
        guard let read = readers[keyword] else {
            throw TextSyntaxError(message: "unknown command '\(keyword)'")
        }
        let command = try read(&words, workspaces)
        try words.end()
        return command
    }

    /// Canonical text form of a model command, matching the grammar accepted by `command(_:)`.
    public static func format(_ command: Command) -> String {
        switch command {
        case let .focus(direction): "focus \(format(direction))"
        case let .focusDisplay(target): "focus \(displayKeyword) \(format(target))"
        case let .move(direction): "move \(format(direction))"
        case let .moveToDisplay(target): "move \(displayKeyword) \(format(target))"
        case let .split(axis): "split \(axis == .horizontal ? "horizontal" : "vertical")"
        case let .resize(direction, amount): "resize \(format(direction)) \(String(format: numberFormat, amount))"
        case .zoomIn: "zoom in"
        case .zoomOut: "zoom out"
        case let .gridMove(direction): "grid \(format(direction))"
        case let .gotoWorkspace(coord): "goto \(coord.x) \(coord.y)"
        case let .sendToWorkspace(coord): "send \(coord.x) \(coord.y)"
        }
    }

    /// Checks for the `display` keyword before window directions so `focus display left` and
    /// `focus left` disambiguate without backtracking.
    private static func parseDirectionOrDisplay(
        _ words: inout Words,
        window: (Direction) -> Command,
        display: (DisplayTarget) -> Command
    ) throws(TextSyntaxError) -> Command {
        if words.peek == displayKeyword {
            _ = try words.next("'\(displayKeyword)'")
            return try display(words.oneOf(displayTargets, "a display target"))
        }
        return try window(words.oneOf(directions, "a direction"))
    }

    /// Accepts either `<workspace-name>` (one word) or `<x> <y>` (two bounded integers). Trailing
    /// words on a coordinate target are rejected by `Words.end()` in `parse(_:workspaces:)`.
    public static func parseWorkspaceTarget(_ words: inout Words, workspaces: WorkspaceMap = .defaults) throws(TextSyntaxError) -> Coord {
        let count = words.rest.count
        if count == 0 {
            throw TextSyntaxError(message: "expected a workspace name or x y coordinates")
        }
        if count == 1 {
            let name = try String(words.next("a workspace name"))
            guard let coord = workspaces.coord(for: name) else {
                throw TextSyntaxError(message: "unknown workspace '\(name)'")
            }
            return coord
        }
        let x = try words.integer()
        let y = try words.integer()
        guard WorkspaceMap.Limit.coordinateRange.contains(x), WorkspaceMap.Limit.coordinateRange.contains(y) else {
            throw TextSyntaxError(message: "workspace coordinate (\(x), \(y)) is out of range")
        }
        return Coord(x: x, y: y)
    }

    private static func format(_ direction: Direction) -> String {
        switch direction {
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        }
    }

    private static func format(_ target: DisplayTarget) -> String {
        switch target {
        case let .direction(direction): format(direction)
        case .next: "next"
        case .prev: "prev"
        }
    }
}

/// The words of one step, read from left to right. Each reader says what it wanted when the word
/// is missing or wrong, so the error names the fix.
public struct Words {
    private var remaining: ArraySlice<Substring>

    public init(_ words: ArraySlice<Substring>) {
        remaining = words
    }

    public init(_ text: String) {
        self.init(text.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)[...])
    }

    public var peek: String? {
        remaining.first.map(String.init)
    }

    /// Remaining unconsumed tokens, exposed so callers can branch on arity without mutating state.
    public var rest: ArraySlice<Substring> {
        remaining
    }

    /// Consumes the next word or fails naming `wanted` so errors identify the missing argument.
    public mutating func next(_ wanted: String) throws(TextSyntaxError) -> Substring {
        guard let word = remaining.popFirst() else {
            throw TextSyntaxError(message: "expected \(wanted)")
        }
        return word
    }

    /// Fails when trailing tokens remain so misspelled extra arguments are never silently ignored.
    public func end() throws(TextSyntaxError) {
        if let extra = remaining.first {
            throw TextSyntaxError(message: "unexpected '\(extra)'")
        }
    }

    public mutating func oneOf<Value>(_ choices: [String: Value], _ wanted: String) throws(TextSyntaxError) -> Value {
        let word = try next(wanted)
        guard let value = choices[String(word)] else {
            throw TextSyntaxError(message: "expected \(wanted), not '\(word)'")
        }
        return value
    }

    public mutating func integer() throws(TextSyntaxError) -> Int {
        let word = try next("a whole number")
        guard let value = Int(word) else {
            throw TextSyntaxError(message: "expected a whole number, not '\(word)'")
        }
        return value
    }

    /// Finite only: "nan" and "inf" parse as numbers, and a scenario that uses one by accident
    /// would give frames that mean nothing. The property run covers those values on purpose.
    public mutating func number() throws(TextSyntaxError) -> Double {
        let word = try next("a number")
        guard let value = Double(word), value.isFinite else {
            throw TextSyntaxError(message: "expected a number, not '\(word)'")
        }
        return value
    }

    /// Parses a non-negative `UInt32` window server ID, rejecting negative and overflowing values.
    public mutating func window() throws(TextSyntaxError) -> WindowID {
        let word = try next("a window number")
        guard let value = UInt32(word) else {
            throw TextSyntaxError(message: "expected a window number, not '\(word)'")
        }
        return WindowID(value)
    }
}
