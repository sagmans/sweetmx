// Workspace directory, binding actions, and validated key-to-action tables for the window manager.
//
// One key combination maps to at most one action. Duplicate bindings (including different spellings
// of the same chord, such as "ctrl+opt+h" and "Option+Control+H") and conflicts with SweetMX's own
// App Search or Clipboard History shortcuts are rejected with exact source line numbers.

import Foundation

/// A validated bijection between workspace names and 2D grid coordinates.
///
/// Initializers are internal so every `WorkspaceMap` held outside `WMCore` comes from either
/// `defaults` or `WMConfig.parse`, guaranteeing unique names and unique coordinates.
public struct WorkspaceMap: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let coord: Coord
    }

    public enum Limit {
        public static let nameLength = 32
        public static let maxCoordinate = 10000
        /// Closed range guard avoids `abs(Int.min)` arithmetic overflow traps on untrusted input.
        public static let coordinateRange = -maxCoordinate ... maxCoordinate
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

    init(entries: [Entry]) {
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

    /// Minimal label for the menu bar beside the SweetMX icon, such as `1`, `W`, `(0,-1)`, or `1 z2`.
    public func menuBarLabel(for summary: WorkspaceSummary) -> String {
        let base = name(for: summary.coord) ?? Self.formatCoord(summary.coord)
        return summary.zoomDepth > 0 ? "\(base) z\(summary.zoomDepth)" : base
    }

    /// Full status line for the SweetMX dropdown menu, such as `Workspace: 1 (0,0) z2`.
    public func menuStatusLine(for summary: WorkspaceSummary) -> String {
        let cell = Self.formatCoord(summary.coord)
        let zoom = summary.zoomDepth > 0 ? " z\(summary.zoomDepth)" : ""
        if let name = name(for: summary.coord) {
            return "Workspace: \(name) \(cell)\(zoom)"
        }
        return "Workspace: \(cell)\(zoom)"
    }

    private static func formatCoord(_ coord: Coord) -> String {
        "(\(coord.x),\(coord.y))"
    }

    /// Validates that a workspace name is non-empty ASCII `[A-Za-z0-9_-]` within the length limit,
    /// so `goto <name>` is always a single unambiguous token.
    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= Limit.nameLength else { return false }
        return name.unicodeScalars.allSatisfy(ASCIIScalar.isIdentifier)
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
    }

    /// Canonical text form of the action, delegating model commands to `CommandText`.
    public var canonicalText: String {
        switch self {
        case .reloadConfig: "\(Keyword.reload) \(Keyword.config)"
        case let .command(command): CommandText.format(command)
        }
    }

    /// Parses one action string from a config file, resolving named workspaces via `workspaces`.
    public static func parse(_ text: String, workspaces: WorkspaceMap) throws(TextSyntaxError) -> BindingAction {
        var words = Words(text)
        if words.peek == Keyword.reload {
            _ = try words.next("a command")
            let target = try String(words.next("'\(Keyword.config)'"))
            guard target == Keyword.config else {
                throw TextSyntaxError(message: "expected '\(Keyword.config)', not '\(target)'")
            }
            try words.end()
            return .reloadConfig
        }
        return try .command(CommandText.parse(&words, workspaces: workspaces))
    }
}

/// One validated key-to-action entry in a `BindingTable`.
public struct Binding: Equatable, Sendable {
    public let chord: KeyChord
    public let action: BindingAction
}

/// Validated 1-to-1 mapping from normalized key combinations to window manager actions.
///
/// Initializers and builders are internal so callers outside `WMCore` only obtain validated tables.
public struct BindingTable: Equatable, Sendable {
    public enum Limit {
        public static let maxBindings = 512
    }

    struct RawEntry: Sendable {
        let key: String
        let action: String
        /// Nil for built-in defaults so a conflict never fabricates a bogus file line number.
        let line: Int?
    }

    public static let empty = BindingTable(entries: [])

    /// Built-in default bindings matching the window manager plan and safe Turkish-QWERTY defaults.
    static let defaultDefinitions: [(key: String, action: String)] = {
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
            // Focus / move windows between displays
            ("ctrl+opt+]", "focus display next"),
            ("ctrl+opt+[", "focus display prev"),
            ("ctrl+opt+shift+]", "move display next"),
            ("ctrl+opt+shift+[", "move display prev"),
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
        // Numbered workspaces: Cmd+1..9 -> 1..9, Cmd+0 -> 10 (and Cmd+Opt to send, avoiding macOS Cmd+Shift+3/4/5 screenshots)
        for index in 1 ... 9 {
            list.append(("cmd+\(index)", "goto \(index)"))
            list.append(("cmd+opt+\(index)", "send \(index)"))
        }
        list.append(("cmd+0", "goto 10"))
        list.append(("cmd+opt+0", "send 10"))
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

    init(entries: [Binding]) {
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

    /// First default workspace name required by `defaultDefinitions` that is absent from
    /// `workspaces`, or `nil` when every default workspace exists.
    static func missingDefaultWorkspace(in workspaces: WorkspaceMap) -> String? {
        WorkspaceMap.defaults.entries.first { workspaces.coord(for: $0.name) == nil }?.name
    }

    /// Validates raw binding entries against the fixed key table, active workspaces, duplicate
    /// chords, and SweetMX's reserved launcher shortcuts.
    static func build(
        from rawEntries: [RawEntry],
        workspaces: WorkspaceMap,
        reserved: [ReservedShortcut] = ReservedShortcut.defaults
    ) throws(ConfigError) -> BindingTable {
        guard rawEntries.count <= Limit.maxBindings else {
            throw ConfigError(
                line: rawEntries[Limit.maxBindings].line,
                message: "config exceeds maximum of \(Limit.maxBindings) bindings"
            )
        }
        let reservedByChord = Dictionary(reserved.map { ($0.chord, $0.owner) }, uniquingKeysWith: { first, _ in first })
        var seenLines: [KeyChord: Int?] = [:]
        var bindings: [Binding] = []
        bindings.reserveCapacity(rawEntries.count)

        for raw in rawEntries {
            let chord: KeyChord
            do {
                chord = try KeyChord.parse(raw.key)
            } catch {
                throw ConfigError(line: raw.line, message: error.message)
            }
            if let owner = reservedByChord[chord] {
                throw ConfigError(line: raw.line, message: "key binding '\(chord.displayName)' conflicts with \(owner)")
            }
            if let firstLine = seenLines[chord] {
                let firstDetail = firstLine.map { " (first bound on line \($0))" } ?? ""
                throw ConfigError(line: raw.line, message: "duplicate key binding '\(chord.displayName)'\(firstDetail)")
            }
            let action: BindingAction
            do {
                action = try BindingAction.parse(raw.action, workspaces: workspaces)
            } catch {
                throw ConfigError(line: raw.line, message: error.message)
            }
            seenLines[chord] = raw.line
            bindings.append(Binding(chord: chord, action: action))
        }
        return BindingTable(entries: bindings)
    }

    /// Builds and validates the built-in default binding table through the same parser and conflict
    /// rules used for user configs, with `line: nil` so defaults never invent file line numbers.
    static func buildDefaults(
        workspaces: WorkspaceMap = .defaults,
        reserved: [ReservedShortcut] = ReservedShortcut.defaults
    ) throws(ConfigError) -> BindingTable {
        let raw = defaultDefinitions.map { RawEntry(key: $0.key, action: $0.action, line: nil) }
        return try build(from: raw, workspaces: workspaces, reserved: reserved)
    }
}
