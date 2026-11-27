// The words of the window manager, as text. A command is written the way a person would say it
// ("zoom in", "move left"). Scenario files, the control tool and, later, the config file all read
// commands, so the words live here once and none of them can drift from the others.
//
// Text comes from outside the model, so every word is checked and a bad one is named in the error.

/// A bad word. The message says what was wanted, so the error names the fix; the caller adds
/// where the text came from.
public struct TextSyntaxError: Error, Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }
}

public enum CommandText {
    public static let directions: [String: Direction] = ["left": .left, "right": .right, "up": .up, "down": .down]
    private static let axes: [String: Axis] = ["horizontal": .horizontal, "vertical": .vertical]
    private static let zooms: [String: Command] = ["in": .zoomIn, "out": .zoomOut]

    /// Every command word and how its arguments are read. A table, so the format is in one place
    /// and a new command is one row.
    public static let readers: [String: @Sendable (inout Words) throws -> Command] = [
        "focus": { try .focus($0.oneOf(directions, "a direction")) },
        "move": { try .move($0.oneOf(directions, "a direction")) },
        "split": { try .split($0.oneOf(axes, "an axis")) },
        "resize": { try .resize($0.oneOf(directions, "a direction"), amount: $0.number()) },
        "zoom": { try $0.oneOf(zooms, "in or out") },
        "grid": { try .gridMove($0.oneOf(directions, "a direction")) },
        "goto": { try .gotoWorkspace(Coord(x: $0.integer(), y: $0.integer())) },
        "send": { try .sendToWorkspace(Coord(x: $0.integer(), y: $0.integer())) },
    ]

    /// Reads one whole command, such as `resize left 0.1`. Words after the command are an error:
    /// a caller must never run something other than what the text says.
    public static func command(_ text: String) throws -> Command {
        var words = Words(text.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)[...])
        let keyword = try String(words.next("a command"))
        guard let read = readers[keyword] else {
            throw TextSyntaxError(message: "unknown command '\(keyword)'")
        }
        let command = try read(&words)
        try words.end()
        return command
    }
}

/// The words of one step, read from left to right. Each reader says what it wanted when the word
/// is missing or wrong, so the error names the fix.
public struct Words {
    private var remaining: ArraySlice<Substring>

    public init(_ words: ArraySlice<Substring>) {
        remaining = words
    }

    public var peek: String? {
        remaining.first.map(String.init)
    }

    public var rest: ArraySlice<Substring> {
        remaining
    }

    public mutating func next(_ wanted: String) throws -> Substring {
        guard let word = remaining.popFirst() else {
            throw TextSyntaxError(message: "expected \(wanted)")
        }
        return word
    }

    public func end() throws {
        if let extra = remaining.first {
            throw TextSyntaxError(message: "unexpected '\(extra)'")
        }
    }

    public mutating func oneOf<Value>(_ choices: [String: Value], _ wanted: String) throws -> Value {
        let word = try next(wanted)
        guard let value = choices[String(word)] else {
            throw TextSyntaxError(message: "expected \(wanted), not '\(word)'")
        }
        return value
    }

    public mutating func integer() throws -> Int {
        let word = try next("a whole number")
        guard let value = Int(word) else {
            throw TextSyntaxError(message: "expected a whole number, not '\(word)'")
        }
        return value
    }

    /// Finite only: "nan" and "inf" parse as numbers, and a scenario that uses one by accident
    /// would give frames that mean nothing. The property run covers those values on purpose.
    public mutating func number() throws -> Double {
        let word = try next("a number")
        guard let value = Double(word), value.isFinite else {
            throw TextSyntaxError(message: "expected a number, not '\(word)'")
        }
        return value
    }

    public mutating func window() throws -> WindowID {
        let word = try next("a window number")
        guard let value = UInt32(word) else {
            throw TextSyntaxError(message: "expected a window number, not '\(word)'")
        }
        return WindowID(value)
    }
}
