// Workspace directory, binding actions, and validated key-to-action tables for the window manager.
//
// One key combination maps to at most one action. Duplicate bindings (including different spellings
// of the same chord, such as "ctrl+opt+h" and "Option+Control+H") and conflicts with SweetMX's own
// App Search or Clipboard History shortcuts are rejected with exact source line numbers.

import Foundation

/// A validated bijection between workspace names and 2D grid coordinates.
///
/// Both directions are unique so a binding can target a workspace by name (`goto W`) and the menu
/// can label the current grid cell unambiguously (`W (0,1)`).
public struct WorkspaceMap: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let coord: Coord

        public init(name: String, coord: Coord) {
            self.name = name
            self.coord = coord
        }
    }

    public enum Limit {
        public static let nameLength = 32
        public static let maxCoordinate = 10000
        public static let maxWorkspaces = 256
    }

    /// Default numbered workspaces on row 0: `"1"`..`"10"` at `(0, 0)`..`(9, 0)`.
    public static let defaultNumberedNames = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "10"]

    /// Default letter workspaces on row 1.
    ///
    /// Omits `E`, `N`, `Q`, `T` (which type `€`, `~`, `@`, `₺` with Option on Turkish-QWERTY-PC)
    /// and `C`, `F`, `H`, `J`, `K`, `L` (commonly used for accented characters or directional
    /// navigation). Every letter remains valid when explicitly configured in `[workspaces]`.
    public static let defaultLetterNames = [
        "A", "B", "D", "G", "I", "M", "O", "P", "R", "S", "U", "V", "W", "X", "Y", "Z",
    ]

    public static let defaults: WorkspaceMap = {
        var entries: [Entry] = []
        for (column, name) in defaultNumberedNames.enumerated() {
            entries.append(Entry(name: name, coord: Coord(x: column, y: 0)))
        }
        for (column, name) in defaultLetterNames.enumerated() {
            entries.append(Entry(name: name, coord: Coord(x: column, y: 1)))
        }
        return WorkspaceMap(entries: entries)
    }()

    public let entries: [Entry]
    private let coordsByName: [String: Coord]
    private let namesByCoord: [Coord: String]

    public init(entries: [Entry]) {
        self.entries = entries
        coordsByName = Dictionary(entries.map { ($0.name, $0.coord) }, uniquingKeysWith: { first, _ in first })
        namesByCoord = Dictionary(entries.map { ($0.coord, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    public func coord(for name: String) -> Coord? {
        coordsByName[name]
    }

    public func name(for coord: Coord) -> String? {
        namesByCoord[coord]
    }

    /// Validates that a workspace name is non-empty ASCII `[A-Za-z0-9_-]` within the length limit,
    /// so `goto <name>` is always a single unambiguous token.
    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= Limit.nameLength else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A, 0x2D, 0x5F: true
            default: false
            }
        }
    }
}

/// What a bound key combination (or future trackpad gesture) triggers when activated.
///
/// Wraps pure model commands separately from `reloadConfig` so `WMCore.reduce` remains completely
/// pure and has no inert no-op commands.
public enum BindingAction: Equatable, Sendable {
    case command(Command)
    case reloadConfig

    private enum Keyword {
        static let reload = "reload"
        static let config = "config"
        static let goto = "goto"
        static let send = "send"
        static let resizeFormat = "%.6g"
    }

    /// Canonical text form of the action, matching `CommandText` for model commands.
    public var canonicalText: String {
        switch self {
        case .reloadConfig:
            "\(Keyword.reload) \(Keyword.config)"
        case let .command(command):
            Self.format(command)
        }
    }

    /// Parses one action string from a config file, resolving named workspaces via `workspaces`.
    public static func parse(_ text: String, workspaces: WorkspaceMap) throws -> BindingAction {
        var words = Words(text.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)[...])
        let keyword = try String(words.next("a command"))
        switch keyword {
        case Keyword.reload:
            let target = try String(words.next("'\(Keyword.config)'"))
            guard target == Keyword.config else {
                throw TextSyntaxError(message: "expected '\(Keyword.config)', not '\(target)'")
            }
            try words.end()
            return .reloadConfig
        case Keyword.goto:
            return try .command(.gotoWorkspace(parseWorkspaceTarget(&words, workspaces: workspaces)))
        case Keyword.send:
            return try .command(.sendToWorkspace(parseWorkspaceTarget(&words, workspaces: workspaces)))
        default:
            return try .command(CommandText.command(text))
        }
    }

    /// Accepts either `<workspace-name>` (one word) or `<x> <y>` (two integers).
    private static func parseWorkspaceTarget(_ words: inout Words, workspaces: WorkspaceMap) throws -> Coord {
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
        try words.end()
        guard abs(x) <= WorkspaceMap.Limit.maxCoordinate, abs(y) <= WorkspaceMap.Limit.maxCoordinate else {
            throw TextSyntaxError(message: "workspace coordinate (\(x), \(y)) is out of range")
        }
        return Coord(x: x, y: y)
    }

    private static func format(_ command: Command) -> String {
        switch command {
        case let .focus(direction): "focus \(format(direction))"
        case let .move(direction): "move \(format(direction))"
        case let .split(axis): "split \(axis == .horizontal ? "horizontal" : "vertical")"
        case let .resize(direction, amount): "resize \(format(direction)) \(String(format: Keyword.resizeFormat, amount))"
        case .zoomIn: "zoom in"
        case .zoomOut: "zoom out"
        case let .gridMove(direction): "grid \(format(direction))"
        case let .gotoWorkspace(coord): "goto \(coord.x) \(coord.y)"
        case let .sendToWorkspace(coord): "send \(coord.x) \(coord.y)"
        }
    }

    private static func format(_ direction: Direction) -> String {
        switch direction {
        case .left: "left"
        case .right: "right"
        case .up: "up"
        case .down: "down"
        }
    }
}

/// One validated key-to-action entry in a `BindingTable`.
public struct Binding: Equatable, Sendable {
    public let chord: KeyChord
    public let action: BindingAction

    public init(chord: KeyChord, action: BindingAction) {
        self.chord = chord
        self.action = action
    }
}

/// Validated 1-to-1 mapping from normalized key combinations to window manager actions.
public struct BindingTable: Equatable, Sendable {
    public enum Limit {
        public static let maxBindings = 512
    }

    public struct RawEntry: Equatable, Sendable {
        public let key: String
        public let action: String
        public let line: Int

        public init(key: String, action: String, line: Int) {
            self.key = key
            self.action = action
            self.line = line
        }
    }

    public static let empty = BindingTable(entries: [])

    /// Built-in default bindings matching the window manager plan and safe Turkish-QWERTY defaults.
    public static let defaultDefinitions: [(key: String, action: String)] = {
        var list: [(String, String)] = [
            // Move across the workspace grid
            ("ctrl+opt+h", "grid left"),
            ("ctrl+opt+j", "grid down"),
            ("ctrl+opt+k", "grid up"),
            ("ctrl+opt+l", "grid right"),
            // Zoom in / out
            ("ctrl+opt+=", "zoom in"),
            ("ctrl+opt+-", "zoom out"),
            // Focus a window
            ("ctrl+opt+left", "focus left"),
            ("ctrl+opt+right", "focus right"),
            ("ctrl+opt+up", "focus up"),
            ("ctrl+opt+down", "focus down"),
            // Move a window
            ("ctrl+opt+shift+h", "move left"),
            ("ctrl+opt+shift+j", "move down"),
            ("ctrl+opt+shift+k", "move up"),
            ("ctrl+opt+shift+l", "move right"),
            // Split horizontal / vertical
            ("ctrl+opt+\\", "split horizontal"),
            ("ctrl+opt+return", "split vertical"),
            // Reload configuration
            ("ctrl+opt+r", "reload config"),
        ]
        // Numbered workspaces: Cmd+1..9 -> 1..9, Cmd+0 -> 10 (and Cmd+Shift to send)
        for index in 1 ... 9 {
            list.append(("cmd+\(index)", "goto \(index)"))
            list.append(("cmd+shift+\(index)", "send \(index)"))
        }
        list.append(("cmd+0", "goto 10"))
        list.append(("cmd+shift+0", "send 10"))
        // Safe letter workspaces: Opt+<letter> to jump, Opt+Shift+<letter> to send
        for name in WorkspaceMap.defaultLetterNames {
            let key = name.asciiLowercased
            list.append(("opt+\(key)", "goto \(name)"))
            list.append(("opt+shift+\(key)", "send \(name)"))
        }
        return list
    }()

    public let entries: [Binding]
    private let actionsByChord: [KeyChord: BindingAction]

    public init(entries: [Binding]) {
        self.entries = entries
        actionsByChord = Dictionary(entries.map { ($0.chord, $0.action) }, uniquingKeysWith: { first, _ in first })
    }

    public var count: Int {
        entries.count
    }

    public var isEmpty: Bool {
        entries.isEmpty
    }

    public func action(for chord: KeyChord) -> BindingAction? {
        actionsByChord[chord]
    }

    /// Validates raw binding entries against the fixed key table, active workspaces, duplicate
    /// chords, and SweetMX's reserved launcher shortcuts.
    public static func build(
        from rawEntries: [RawEntry],
        workspaces: WorkspaceMap,
        reserved: [ReservedShortcut] = ReservedShortcut.defaults
    ) throws(ConfigError) -> BindingTable {
        guard rawEntries.count <= Limit.maxBindings else {
            throw ConfigError(line: rawEntries[Limit.maxBindings].line, message: "config exceeds maximum of \(Limit.maxBindings) bindings")
        }
        let reservedByChord = Dictionary(reserved.map { ($0.chord, $0.owner) }, uniquingKeysWith: { first, _ in first })
        var seenLines: [KeyChord: Int] = [:]
        var bindings: [Binding] = []
        bindings.reserveCapacity(rawEntries.count)

        for raw in rawEntries {
            let chord: KeyChord
            do {
                chord = try KeyChord.parse(raw.key)
            } catch let error as TextSyntaxError {
                throw ConfigError(line: raw.line, message: error.message)
            } catch {
                throw ConfigError(line: raw.line, message: String(describing: error))
            }
            if let owner = reservedByChord[chord] {
                throw ConfigError(line: raw.line, message: "key binding '\(chord.displayName)' conflicts with \(owner)")
            }
            if let firstLine = seenLines[chord] {
                throw ConfigError(
                    line: raw.line,
                    message: "duplicate key binding '\(chord.displayName)' (first bound on line \(firstLine))"
                )
            }
            let action: BindingAction
            do {
                action = try BindingAction.parse(raw.action, workspaces: workspaces)
            } catch let error as TextSyntaxError {
                throw ConfigError(line: raw.line, message: error.message)
            } catch {
                throw ConfigError(line: raw.line, message: String(describing: error))
            }
            seenLines[chord] = raw.line
            bindings.append(Binding(chord: chord, action: action))
        }
        return BindingTable(entries: bindings)
    }

    /// Builds and validates the built-in default binding table through the same parser and conflict
    /// rules used for user configs.
    public static func buildDefaults(
        workspaces: WorkspaceMap = .defaults,
        reserved: [ReservedShortcut] = ReservedShortcut.defaults
    ) throws(ConfigError) -> BindingTable {
        let raw = defaultDefinitions.enumerated().map { index, pair in
            RawEntry(key: pair.key, action: pair.action, line: index + 1)
        }
        return try build(from: raw, workspaces: workspaces, reserved: reserved)
    }
}
