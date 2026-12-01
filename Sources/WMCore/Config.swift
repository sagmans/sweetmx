// Window manager configuration model and untrusted TOML loader.
//
// Pure Foundation value parsing only (all filesystem I/O stays in `WMPlatform` or `wm-sim`).
// Every config text is treated as untrusted input: size, sections, types, ranges, workspace names,
// key names, commands, duplicate chords, and conflicts with SweetMX's launcher shortcuts are
// validated before any value reaches the window engine or hotkey registry.

import Foundation

/// Validated window manager configuration: gaps, named workspaces, and key bindings.
public struct WMConfig: Equatable, Sendable {
    public enum Limit {
        public static let fileBytes = TOMLReader.Limit.fileBytes
        public static let maxGap = 1000.0
    }

    private enum SectionName {
        static let gaps = "gaps"
        static let workspaces = "workspaces"
        static let bindings = "bindings"
    }

    private enum GapKey {
        static let inner = "inner"
        static let outer = "outer"
    }

    public let gaps: Gaps
    public let workspaces: WorkspaceMap
    public let bindings: BindingTable

    /// Builds the built-in default config validated against `reserved`.
    public static func defaults(reserved: [ReservedShortcut] = ReservedShortcut.defaults) throws(ConfigError) -> WMConfig {
        let bindings = try defaultBindings(workspaces: .defaults, workspacesLine: nil, reserved: reserved)
        return WMConfig(gaps: .none, workspaces: .defaults, bindings: bindings)
    }

    /// Parses and validates TOML config text against `reserved` SweetMX shortcuts.
    ///
    /// Missing sections fall back to their defaults (`[gaps]` -> none, `[workspaces]` -> built-in
    /// grid map, `[bindings]` -> built-in bindings). When `[bindings]` is present, it replaces the
    /// default binding table completely so users can unbind or rebind any default shortcut.
    public static func parse(_ text: String, reserved: [ReservedShortcut] = ReservedShortcut.defaults) throws(ConfigError) -> WMConfig {
        let document = try TOMLReader.parse(text)
        if let first = document.rootEntries.first {
            throw ConfigError(
                line: first.line,
                message: "setting '\(first.key)' must appear inside [\(SectionName.gaps)], [\(SectionName.workspaces)], or [\(SectionName.bindings)]"
            )
        }

        var gapsSection: TOMLDocument.Section?
        var workspacesSection: TOMLDocument.Section?
        var bindingsSection: TOMLDocument.Section?
        for section in document.sections {
            switch section.name {
            case SectionName.gaps: gapsSection = section
            case SectionName.workspaces: workspacesSection = section
            case SectionName.bindings: bindingsSection = section
            default: throw ConfigError(line: section.line, message: "unknown section '[\(section.name)]'")
            }
        }

        let gaps = try gapsSection.map(parseGaps) ?? .none
        let workspaces = try workspacesSection.map(parseWorkspaces) ?? .defaults
        let bindings: BindingTable = if let bindingsSection {
            try parseBindings(bindingsSection, workspaces: workspaces, reserved: reserved)
        } else {
            try defaultBindings(workspaces: workspaces, workspacesLine: workspacesSection?.line, reserved: reserved)
        }
        return WMConfig(gaps: gaps, workspaces: workspaces, bindings: bindings)
    }

    /// Deterministic line-by-line text summary used by `wm-sim` scenario checks.
    public func summaryLines() -> [String] {
        var lines = ["gaps \(String(format: CommandText.numberFormat, gaps.inner)) \(String(format: CommandText.numberFormat, gaps.outer))"]
        for entry in workspaces.entries {
            lines.append("workspace \(entry.name) \(entry.coord.x),\(entry.coord.y)")
        }
        for binding in bindings.entries {
            lines.append("bind \(binding.chord.displayName) -> \(binding.action.canonicalText)")
        }
        return lines
    }

    // MARK: - Section Validators

    private static func parseGaps(_ section: TOMLDocument.Section) throws(ConfigError) -> Gaps {
        var inner: Double?
        var outer: Double?
        var seenLines: [String: Int] = [:]

        for entry in section.entries {
            if let firstLine = seenLines[entry.key] {
                throw ConfigError(line: entry.line, message: "duplicate setting '\(entry.key)' in [\(SectionName.gaps)] (first defined on line \(firstLine))")
            }
            seenLines[entry.key] = entry.line
            switch entry.key {
            case GapKey.inner:
                inner = try parseGapValue(entry.value, key: entry.key, line: entry.line)
            case GapKey.outer:
                outer = try parseGapValue(entry.value, key: entry.key, line: entry.line)
            default:
                throw ConfigError(line: entry.line, message: "unknown setting '\(entry.key)' in [\(SectionName.gaps)]")
            }
        }
        return Gaps(inner: inner ?? 0, outer: outer ?? 0)
    }

    private static func parseGapValue(_ value: TOMLDocument.Value, key: String, line: Int) throws(ConfigError) -> Double {
        let number: Double
        switch value {
        case let .integer(intValue): number = Double(intValue)
        case let .float(floatValue): number = floatValue
        default:
            throw ConfigError(line: line, message: "gap '\(key)' must be a number, not \(value.kindDescription)")
        }
        guard number.isFinite, number >= 0, number <= Limit.maxGap else {
            throw ConfigError(line: line, message: "gap '\(key)' must be between 0 and \(Int(Limit.maxGap))")
        }
        return number
    }

    private static func parseWorkspaces(_ section: TOMLDocument.Section) throws(ConfigError) -> WorkspaceMap {
        guard section.entries.count <= WorkspaceMap.Limit.maxWorkspaces else {
            throw ConfigError(
                line: section.entries[WorkspaceMap.Limit.maxWorkspaces].line,
                message: "config exceeds maximum of \(WorkspaceMap.Limit.maxWorkspaces) workspaces"
            )
        }
        var entries: [WorkspaceMap.Entry] = []
        var seenNames: [String: Int] = [:]
        var seenCoords: [Coord: (name: String, line: Int)] = [:]

        for entry in section.entries {
            guard WorkspaceMap.isValidName(entry.key) else {
                throw ConfigError(line: entry.line, message: "invalid workspace name '\(entry.key)'")
            }
            if let firstLine = seenNames[entry.key] {
                throw ConfigError(line: entry.line, message: "duplicate workspace '\(entry.key)' (first defined on line \(firstLine))")
            }
            let coord = try parseCoord(entry.value, name: entry.key, line: entry.line)
            if let existing = seenCoords[coord] {
                throw ConfigError(
                    line: entry.line,
                    message: "duplicate workspace coordinate (\(coord.x), \(coord.y)) for '\(entry.key)' (first assigned to '\(existing.name)' on line \(existing.line))"
                )
            }
            seenNames[entry.key] = entry.line
            seenCoords[coord] = (entry.key, entry.line)
            entries.append(WorkspaceMap.Entry(name: entry.key, coord: coord))
        }
        return WorkspaceMap(entries: entries)
    }

    private static func parseCoord(_ value: TOMLDocument.Value, name: String, line: Int) throws(ConfigError) -> Coord {
        guard case let .array(elements) = value else {
            throw ConfigError(line: line, message: "workspace '\(name)' must be an [x, y] array, not \(value.kindDescription)")
        }
        guard elements.count == 2, case let .integer(x) = elements[0], case let .integer(y) = elements[1] else {
            throw ConfigError(line: line, message: "workspace '\(name)' must be an [x, y] pair of integers")
        }
        guard WorkspaceMap.Limit.coordinateRange.contains(x), WorkspaceMap.Limit.coordinateRange.contains(y) else {
            throw ConfigError(
                line: line,
                message: "workspace '\(name)' coordinate (\(x), \(y)) must be within -\(WorkspaceMap.Limit.maxCoordinate)...\(WorkspaceMap.Limit.maxCoordinate)"
            )
        }
        return Coord(x: x, y: y)
    }

    private static func parseBindings(
        _ section: TOMLDocument.Section,
        workspaces: WorkspaceMap,
        reserved: [ReservedShortcut]
    ) throws(ConfigError) -> BindingTable {
        var rawEntries: [BindingTable.RawEntry] = []
        rawEntries.reserveCapacity(section.entries.count)
        for entry in section.entries {
            guard case let .string(actionText) = entry.value else {
                throw ConfigError(line: entry.line, message: "binding '\(entry.key)' must map to a command string, not \(entry.value.kindDescription)")
            }
            rawEntries.append(BindingTable.RawEntry(key: entry.key, action: actionText, line: entry.line))
        }
        do {
            return try BindingTable.build(from: rawEntries, workspaces: workspaces, reserved: reserved)
        } catch {
            switch error {
            case let .config(configError), let .missingWorkspace(configError):
                throw configError
            }
        }
    }

    private static func defaultBindings(
        workspaces: WorkspaceMap,
        workspacesLine: Int?,
        reserved: [ReservedShortcut]
    ) throws(ConfigError) -> BindingTable {
        do {
            return try BindingTable.buildDefaults(workspaces: workspaces, reserved: reserved)
        } catch {
            switch error {
            case let .missingWorkspace(configError):
                if let workspacesLine {
                    throw ConfigError(
                        line: workspacesLine,
                        message: "default bindings incompatible with custom [\(SectionName.workspaces)] (\(configError.message)); define [\(SectionName.bindings)] explicitly"
                    )
                }
                throw configError
            case let .config(configError):
                throw configError
            }
        }
    }
}
