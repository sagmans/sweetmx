// Validated workspace name-to-coordinate directory for the window manager.
//
// Kept below `CommandText`, `AppRules`, and `Bindings` so command parsing, rule resolution, and
// key-binding validation share one workspace bijection without pulling in binding tables.

/// A validated bijection between workspace names and 2D grid coordinates.
///
/// Initializers are internal so every `WorkspaceMap` held outside `WMCore` comes from either
/// `defaults` or `WMConfig.parse`, guaranteeing unique names and unique coordinates.
public struct WorkspaceMap: Equatable, Sendable {
    /// Pairs one validated ASCII identifier with its unique 2D grid coordinate.
    public struct Entry: Equatable, Sendable {
        public let name: String
        public let coord: Coord
    }

    /// Resource ceilings bounding menu labels, coordinate spans, and config table size.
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

    /// Default map placing numbered workspaces on row 0 and safe letter workspaces on row 1 so both
    /// bands sit adjacent on the 2D grid.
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

    /// Preserved in declaration order for deterministic config summaries.
    public let entries: [Entry]
    private let coordsByName: [String: Coord]
    private let namesByCoord: [Coord: String]

    /// `uniquingKeysWith` is defensive only; config validation enforces a strict bijection.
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

    /// Compact `(x,y)` without spaces to fit menu bar width and match status line formatting.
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
