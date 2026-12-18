// Binding actions and validated key/gesture-to-action tables for the window manager.
//
// Each key combination or trackpad gesture maps to at most one action. Duplicate bindings (including
// different spellings of the same chord or gesture, such as "ctrl+opt+h" / "Option+Control+H" or
// "swipe-left-4" / "Swipe Left 4") and conflicts with SweetMX's own App Search or Clipboard History
// shortcuts are rejected with exact source line numbers.

import Foundation

/// What a bound key combination or trackpad gesture triggers when activated.
///
/// Wraps pure model commands separately from `reloadConfig` so `WMCore.reduce` remains completely
/// pure and has no inert no-op commands.
public enum BindingAction: Equatable, Sendable {
    /// Pure state transition executed through `WMCore.reduce`.
    case command(Command)
    /// Host-side config reload handled by the controller outside `WMCore.reduce`.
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

/// What triggers an entry in `[bindings]`: either a normalized keyboard chord or a fixed trackpad
/// gesture from `TrackpadGesture`.
enum BindingTrigger: Hashable, Sendable {
    case key(KeyChord)
    case gesture(TrackpadGesture)

    var displayName: String {
        switch self {
        case let .key(chord): chord.displayName
        case let .gesture(gesture): gesture.displayName
        }
    }

    var kindName: String {
        switch self {
        case .key: "key"
        case .gesture: "gesture"
        }
    }

    static func parse(_ raw: String) throws(TextSyntaxError) -> BindingTrigger {
        // Pass raw un-trimmed text to every parser so each owns its whitespace contract: gestures
        // reject non-ASCII-space whitespace, while key chords reject newlines and control breaks.
        if let gesture = TrackpadGesture.named(raw) {
            return .gesture(gesture)
        }
        if TrackpadGesture.looksLikeGesture(raw) {
            throw TextSyntaxError(message: "unknown gesture name '\(raw)'")
        }
        return try .key(KeyChord.parse(raw))
    }
}

/// One validated key-to-action entry in a `BindingTable`.
public struct Binding: Equatable, Sendable {
    public let chord: KeyChord
    public let action: BindingAction
}

/// One validated trackpad-gesture-to-action entry in a `BindingTable`.
public struct GestureBinding: Equatable, Sendable {
    public let gesture: TrackpadGesture
    public let action: BindingAction
}

/// Validated 1-to-1 mapping from normalized key combinations and trackpad gestures to window manager actions.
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

    public static let empty = BindingTable(keyEntries: [], gestureEntries: [])

    /// Built-in default bindings avoiding macOS screenshot chords (`Cmd+Shift+3/4/5`) and
    /// Turkish-QWERTY Option characters.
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
        // Trackpad gestures follow natural scrolling: swiping left pushes content left to reveal
        // the workspace on the right, and pinching out zooms in.
        list.append((TrackpadGesture.swipeLeft.rawValue, "grid right"))
        list.append((TrackpadGesture.swipeRight.rawValue, "grid left"))
        list.append((TrackpadGesture.swipeUp.rawValue, "grid down"))
        list.append((TrackpadGesture.swipeDown.rawValue, "grid up"))
        list.append((TrackpadGesture.pinchOut.rawValue, "zoom in"))
        list.append((TrackpadGesture.pinchIn.rawValue, "zoom out"))
        return list
    }()

    public let keyEntries: [Binding]
    public let gestureEntries: [GestureBinding]
    private let actionsByChord: [KeyChord: BindingAction]
    private let actionsByGesture: [TrackpadGesture: BindingAction]

    init(keyEntries: [Binding], gestureEntries: [GestureBinding] = []) {
        self.keyEntries = keyEntries
        self.gestureEntries = gestureEntries
        actionsByChord = Dictionary(keyEntries.map { ($0.chord, $0.action) }, uniquingKeysWith: { first, _ in first })
        actionsByGesture = Dictionary(gestureEntries.map { ($0.gesture, $0.action) }, uniquingKeysWith: { first, _ in first })
    }

    /// Total validated bindings across keyboard shortcuts and trackpad gestures.
    public var count: Int {
        keyEntries.count + gestureEntries.count
    }

    public var isEmpty: Bool {
        keyEntries.isEmpty && gestureEntries.isEmpty
    }

    public func action(for chord: KeyChord) -> BindingAction? {
        actionsByChord[chord]
    }

    public func action(for gesture: TrackpadGesture) -> BindingAction? {
        actionsByGesture[gesture]
    }

    /// First default workspace name required by `defaultDefinitions` that is absent from
    /// `workspaces`, or `nil` when every default workspace exists.
    static func missingDefaultWorkspace(in workspaces: WorkspaceMap) -> String? {
        WorkspaceMap.defaults.entries.first { workspaces.coord(for: $0.name) == nil }?.name
    }

    /// Validates raw binding entries against the fixed key and gesture allowlists, active workspaces,
    /// duplicate chords or gestures, and SweetMX's reserved launcher shortcuts.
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
        var seenLines: [BindingTrigger: Int?] = [:]
        var keyBindings: [Binding] = []
        var gestureBindings: [GestureBinding] = []
        keyBindings.reserveCapacity(rawEntries.count)

        for raw in rawEntries {
            let trigger = try parseTrigger(raw)
            // Check reserved SweetMX shortcuts before duplicates so users see the owning feature name.
            if case let .key(chord) = trigger, let owner = reservedByChord[chord] {
                throw ConfigError(line: raw.line, message: "key binding '\(chord.displayName)' conflicts with \(owner)")
            }
            if let firstLine = seenLines[trigger] {
                let firstDetail = firstLine.map { " (first bound on line \($0))" } ?? ""
                throw ConfigError(line: raw.line, message: "duplicate \(trigger.kindName) binding '\(trigger.displayName)'\(firstDetail)")
            }
            let action = try parseAction(raw, workspaces: workspaces)
            seenLines[trigger] = raw.line
            switch trigger {
            case let .key(chord): keyBindings.append(Binding(chord: chord, action: action))
            case let .gesture(gesture): gestureBindings.append(GestureBinding(gesture: gesture, action: action))
            }
        }
        return BindingTable(keyEntries: keyBindings, gestureEntries: gestureBindings)
    }

    /// Lifts trigger syntax errors into `ConfigError` carrying the entry's line (nil for defaults).
    private static func parseTrigger(_ raw: RawEntry) throws(ConfigError) -> BindingTrigger {
        do {
            return try BindingTrigger.parse(raw.key)
        } catch {
            throw ConfigError(line: raw.line, message: error.message)
        }
    }

    /// Lifts action syntax errors into `ConfigError` carrying the entry's line (nil for defaults).
    private static func parseAction(_ raw: RawEntry, workspaces: WorkspaceMap) throws(ConfigError) -> BindingAction {
        do {
            return try BindingAction.parse(raw.action, workspaces: workspaces)
        } catch {
            throw ConfigError(line: raw.line, message: error.message)
        }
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
